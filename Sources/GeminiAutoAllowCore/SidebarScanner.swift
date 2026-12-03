import ApplicationServices
import Foundation

public struct SidebarConversationItem<Node: Equatable> {
    public let pressTarget: Node
    public let cleanTitle: String
    public let rawLabel: String
    public let isSelected: Bool
    public let hasNeedsInputFlag: Bool

    public init(
        pressTarget: Node,
        cleanTitle: String,
        rawLabel: String,
        isSelected: Bool,
        hasNeedsInputFlag: Bool
    ) {
        self.pressTarget = pressTarget
        self.cleanTitle = cleanTitle
        self.rawLabel = rawLabel
        self.isSelected = isSelected
        self.hasNeedsInputFlag = hasNeedsInputFlag
    }
}

public struct SidebarScanResult<Node: Equatable> {
    public let windowChatTitle: String
    public let selectedConversation: SidebarConversationItem<Node>?
    public let flaggedBackgroundConversations: [SidebarConversationItem<Node>]
    public let allConversations: [SidebarConversationItem<Node>]

    public init(
        windowChatTitle: String,
        selectedConversation: SidebarConversationItem<Node>?,
        flaggedBackgroundConversations: [SidebarConversationItem<Node>],
        allConversations: [SidebarConversationItem<Node>]
    ) {
        self.windowChatTitle = windowChatTitle
        self.selectedConversation = selectedConversation
        self.flaggedBackgroundConversations = flaggedBackgroundConversations
        self.allConversations = allConversations
    }
}

private let staticSidebarChromeLabels: Set<String> = [
    "sidebar", "hide sidebar", "show sidebar", "close sidebar", "sidebar collapsed", "sidebar expanded",
    "new chat", "search", "chats", "projects", "all projects", "new project", "all notebooks",
    "all", "in progress", "needs attention", "needs input", "ready", "more", "customize",
    "library", "gems", "images", "videos", "scheduled actions", "daily brief", "business",
    "students", "connected apps", "notifications", "mode toggle", "chat", "spark", "beta",
    "pinned", "unread", "collapsed", "expanded",
    "侧边栏", "隐藏侧边栏", "显示侧边栏", "关闭侧边栏", "发起新对话", "新对话", "新建对话", "搜索",
    "对话", "项目", "所有项目", "新建项目", "全部", "进行中", "需要注意", "需要处理的对话",
    "已就绪", "更多", "自定义", "资料库", "通知", "关联的应用", "已固定", "未读",
]

private let attentionPhraseTokens: [String] = [
    "needs attention",
    "needs input",
    "waiting for input",
    "waiting for your input",
    "task needs your input",
    "需要注意",
    "需要你输入",
    "需要处理的对话",
    "需要你的批准",
]

private let exactFlagIconLabels: Set<String> = [
    "flag", "flag.fill", "旗标", "橙色旗标",
]

public enum ConversationTitleMatcher {
    /// Extracts `"Sample Engineering Mode"` from `"Gemini — Sample Engineering Mode"`.
    public static func extractChatTitle(fromWindowTitle rawWindowTitle: String?) -> String {
        guard let raw = rawWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return "" }
        for sep in ["Gemini — ", "Gemini - ", "Gemini – "] {
            if raw.hasPrefix(sep) {
                return String(raw.dropFirst(sep.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return raw == "Gemini" ? "" : raw
    }

    /// Strips selection/status prefixes & suffixes for clean comparison.
    public static func cleanSidebarTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Selected: ", "已选择：", "已选择: "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for suffix in [
            ", Needs attention", "，需要注意", ", Needs input", "，需要输入",
            ", In progress", "，进行中", ", Pinned", "，已固定", ", Unread", "，未读",
        ] {
            if s.lowercased().hasSuffix(suffix.lowercased()) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    public static func stripTrailingEllipsis(_ title: String) -> String {
        var s = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("...") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasSuffix("…") {
            s = String(s.dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    /// Handles sidebar truncation like `"Sample Engineering Mod…"` matching window title `"Sample Engineering Mode"`.
    public static func titlesMatch(_ sidebarTitle: String, _ otherTitle: String) -> Bool {
        let a = stripTrailingEllipsis(sidebarTitle).lowercased()
        let b = stripTrailingEllipsis(otherTitle).lowercased()
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let shorterCount = min(a.count, b.count)
        guard shorterCount >= 6 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    public static func containsAttentionMarker(_ text: String?) -> Bool {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        if exactFlagIconLabels.contains(lower) {
            return true
        }
        for token in attentionPhraseTokens where lower.contains(token) {
            return true
        }
        return false
    }
}

public struct SidebarScanner<Reader: AXTreeReading> {
    private let reader: Reader
    private let nodeBudget: Int
    private let maxDepth: Int

    public init(reader: Reader, nodeBudget: Int = 550, maxDepth: Int = 18) {
        self.reader = reader
        self.nodeBudget = nodeBudget
        self.maxDepth = maxDepth
    }

    /// Front-first (left-to-right BFS) scan so the left Sidebar conversation list is
    /// inspected immediately without spending node budget on deep chat messages.
    public func scanSidebar(in window: Reader.Node) -> SidebarScanResult<Reader.Node> {
        let windowChatTitle = ConversationTitleMatcher.extractChatTitle(
            fromWindowTitle: reader.title(of: window)
        )

        var budget = nodeBudget
        var queue: [(Reader.Node, Int)] = [(window, 0)]
        var qIndex = 0

        var allItems: [SidebarConversationItem<Reader.Node>] = []
        var seenTitles = Set<String>()

        while qIndex < queue.count, budget > 0 {
            let (node, depth) = queue[qIndex]
            qIndex += 1
            budget -= 1

            let role = reader.role(of: node) ?? ""
            if role == "AXMenuBar" || role == "AXMenu" || role == "AXToolbar" {
                continue
            }

            if (role == "AXButton" || role == "AXRow" || role == "AXCell" || role == "AXGroup"),
               reader.isEnabled(node),
               let item = evaluateCandidateRow(node, windowChatTitle: windowChatTitle) {
                let key = item.cleanTitle.lowercased()
                if seenTitles.insert(key).inserted {
                    allItems.append(item)
                }
                continue
            }

            guard depth < maxDepth else { continue }
            for child in reader.children(of: node) {
                queue.append((child, depth + 1))
            }
        }

        let selected = allItems.first(where: \.isSelected)
        let flaggedBackground = allItems.filter { $0.hasNeedsInputFlag && !$0.isSelected }

        return SidebarScanResult(
            windowChatTitle: windowChatTitle,
            selectedConversation: selected,
            flaggedBackgroundConversations: flaggedBackground,
            allConversations: allItems
        )
    }

    public func findConversationRow(
        matchingTitle targetTitle: String,
        in window: Reader.Node
    ) -> SidebarConversationItem<Reader.Node>? {
        let scan = scanSidebar(in: window)
        return scan.allConversations.first {
            ConversationTitleMatcher.titlesMatch($0.cleanTitle, targetTitle)
        }
    }

    private func evaluateCandidateRow(
        _ node: Reader.Node,
        windowChatTitle: String
    ) -> SidebarConversationItem<Reader.Node>? {
        let role = reader.role(of: node) ?? ""
        let directTitle = reader.title(of: node)
        let directDesc = reader.description(of: node)
        let directVal = reader.value(of: node)
        let directId = reader.identifier(of: node)

        // If this node's own direct label is a static container/chrome label (like "Sidebar" or "Chats"),
        // it is a container — return nil so BFS descends into its child rows!
        for direct in [directTitle, directDesc] {
            if let cleaned = direct.map(ConversationTitleMatcher.cleanSidebarTitle),
               !cleaned.isEmpty,
               staticSidebarChromeLabels.contains(cleaned.lowercased()) {
                return nil
            }
        }

        let directKids = reader.children(of: node)
        if role == "AXGroup" && directKids.count > 6 {
            return nil
        }

        var hasFlag = ConversationTitleMatcher.containsAttentionMarker(directVal)
            || ConversationTitleMatcher.containsAttentionMarker(directDesc)
            || ConversationTitleMatcher.containsAttentionMarker(directId)

        var selectedByPrefix = false
        for raw in [directTitle, directDesc, directVal].compactMap({ $0 }) {
            if raw.hasPrefix("Selected: ") || raw.hasPrefix("已选择：") || raw.hasPrefix("已选择: ") {
                selectedByPrefix = true
            }
        }

        var candidateTextFragments: [String] = []
        for s in [directTitle, directDesc] {
            if let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                candidateTextFragments.append(trimmed)
            }
        }

        var pressNode = node
        var primaryChildButtons = 0
        var childRowsCount = 0
        var childBudget = 16

        func inspectShallow(_ current: Reader.Node, depth: Int) {
            guard depth <= 2, childBudget > 0 else { return }
            for child in reader.children(of: current) {
                guard childBudget > 0 else { return }
                childBudget -= 1

                let cRole = reader.role(of: child) ?? ""
                let cTitle = reader.title(of: child)
                let cDesc = reader.description(of: child)
                let cVal = reader.value(of: child)
                let cId = reader.identifier(of: child)

                if cRole == "AXRow" || cRole == "AXCell" || cRole == "AXOutline" || cRole == "AXTable" || cRole == "AXScrollArea" {
                    childRowsCount += 1
                }

                if cRole == "AXButton", reader.isEnabled(child) {
                    let lbl = reader.label(of: child) ?? ""
                    let cleanLbl = ConversationTitleMatcher.cleanSidebarTitle(lbl)
                    if !cleanLbl.isEmpty,
                       !staticSidebarChromeLabels.contains(cleanLbl.lowercased()),
                       !ConversationTitleMatcher.containsAttentionMarker(lbl) {
                        if primaryChildButtons == 0 {
                            pressNode = child
                        }
                        primaryChildButtons += 1
                    }
                }

                if ConversationTitleMatcher.containsAttentionMarker(cVal)
                    || ConversationTitleMatcher.containsAttentionMarker(cDesc)
                    || ConversationTitleMatcher.containsAttentionMarker(cTitle)
                    || ConversationTitleMatcher.containsAttentionMarker(cId) {
                    hasFlag = true
                }

                for text in [cTitle, cVal, cDesc] {
                    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !trimmed.isEmpty else { continue }
                    if !ConversationTitleMatcher.containsAttentionMarker(trimmed) {
                        candidateTextFragments.append(trimmed)
                    }
                }

                inspectShallow(child, depth: depth + 1)
            }
        }

        inspectShallow(node, depth: 1)

        // Any node containing multiple conversation buttons or nested rows/tables/scrollAreas is a
        // list/section container, NOT an individual row — return nil so BFS visits each child row!
        if childRowsCount > 0 || primaryChildButtons > 1 {
            return nil
        }

        if role == "AXGroup" && primaryChildButtons == 0 && directTitle == nil && directDesc == nil {
            return nil
        }

        guard let primaryRaw = candidateTextFragments.first(where: { frag in
            let cleaned = ConversationTitleMatcher.cleanSidebarTitle(frag)
            return !cleaned.isEmpty && !staticSidebarChromeLabels.contains(cleaned.lowercased())
        }) else {
            return nil
        }

        let cleanTitle = ConversationTitleMatcher.cleanSidebarTitle(primaryRaw)
        guard !cleanTitle.isEmpty,
              !staticSidebarChromeLabels.contains(cleanTitle.lowercased()) else {
            return nil
        }
        if cleanTitle.lowercased().hasPrefix("filter chats") || cleanTitle.hasPrefix("按任务状态筛选") {
            return nil
        }
        if ButtonKind.isAllowLabel(cleanTitle) || ButtonKind.isDenyLabel(cleanTitle) {
            return nil
        }

        let isSelected = reader.isSelected(node)
            || selectedByPrefix
            || (!windowChatTitle.isEmpty && ConversationTitleMatcher.titlesMatch(cleanTitle, windowChatTitle))

        guard hasFlag || isSelected || (!cleanTitle.contains("\n") && cleanTitle.count <= 90 && role != "AXGroup") else {
            return nil
        }

        return SidebarConversationItem(
            pressTarget: pressNode,
            cleanTitle: cleanTitle,
            rawLabel: primaryRaw,
            isSelected: isSelected,
            hasNeedsInputFlag: hasFlag
        )
    }
}
