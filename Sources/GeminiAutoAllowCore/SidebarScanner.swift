import ApplicationServices
import CoreGraphics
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
    "pinned", "unread", "collapsed", "expanded", "ask gemini", "what’s next?", "what's next?",
    "review risks",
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

    public static func isChatTranscriptBoilerplate(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("i need to run a command")
            || lower.contains("review the risks")
            || lower.contains("review actions and info")
            || lower.hasPrefix("run command")
    }
}

public struct SidebarScanner<Reader: AXTreeReading> {
    private let reader: Reader
    private let nodeBudget: Int
    private let maxDepth: Int

    public init(reader: Reader, nodeBudget: Int = 220, maxDepth: Int = 14) {
        self.reader = reader
        self.nodeBudget = nodeBudget
        self.maxDepth = maxDepth
    }

    /// Fast O(N) front-first BFS strictly confined to the Left Sidebar region.
    /// Uses both `AXSplitGroup` left-pane pruning and window-relative X/width geometry
    /// so right-hand SwiftUI chat transcript cards (`Implemented certificate fixes...`,
    /// `I need to run a command...`) are NEVER visited or false-matched as sidebar rows!
    public func scanSidebar(in window: Reader.Node) -> SidebarScanResult<Reader.Node> {
        let windowChatTitle = ConversationTitleMatcher.extractChatTitle(
            fromWindowTitle: reader.title(of: window)
        )
        let windowFrame = reader.frame(of: window)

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
            if role == "AXWebArea"
                || role == "AXMenuBar"
                || role == "AXMenu"
                || role == "AXToolbar"
                || role == "AXTextArea"
                || role == "AXTextField"
                || role == "AXScrollBar" {
                continue
            }

            // Geometric pruning: if a container or control clearly starts in the right-hand
            // chat detail pane (offset > 200pt from window left edge on a wide window), skip its entire subtree!
            if depth > 0,
               let winF = windowFrame, winF.width > 520,
               let nodeF = reader.frame(of: node) {
                let relX = nodeF.minX - winF.minX
                if relX > 200 {
                    continue
                }
            }

            // For AXSplitGroup, only descend into the leftmost sidebar pane!
            if role == "AXSplitGroup" {
                let kids = reader.children(of: node)
                if let winF = windowFrame, winF.width > 520 {
                    for child in kids {
                        if let cf = reader.frame(of: child) {
                            if (cf.minX - winF.minX) <= 120 && cf.width <= 420 {
                                queue.append((child, depth + 1))
                            }
                        } else {
                            queue.append((child, depth + 1))
                        }
                    }
                } else if let firstPane = kids.first {
                    queue.append((firstPane, depth + 1))
                }
                continue
            }

            if role == "AXButton" || role == "AXRow" || role == "AXCell" {
                if isWithinSidebarGeometry(node: node, windowFrame: windowFrame),
                   reader.isEnabled(node),
                   let item = evaluateCandidateRow(node, role: role, windowChatTitle: windowChatTitle) {
                    let key = item.cleanTitle.lowercased()
                    if seenTitles.insert(key).inserted {
                        allItems.append(item)
                    }
                    continue
                }
            } else if role == "AXGroup" {
                let dTitle = reader.title(of: node)
                let dDesc = reader.description(of: node)
                let dVal = reader.value(of: node)
                if dTitle != nil || dDesc != nil || dVal != nil,
                   isWithinSidebarGeometry(node: node, windowFrame: windowFrame),
                   reader.isEnabled(node),
                   let item = evaluateCandidateRow(
                       node,
                       role: role,
                       prefetched: (dTitle, dDesc, dVal),
                       windowChatTitle: windowChatTitle
                   ) {
                    let key = item.cleanTitle.lowercased()
                    if seenTitles.insert(key).inserted {
                        allItems.append(item)
                    }
                    continue
                }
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

    private func isWithinSidebarGeometry(node: Reader.Node, windowFrame: CGRect?) -> Bool {
        guard let winF = windowFrame, winF.width > 520,
              let nodeF = reader.frame(of: node) else {
            return true
        }
        let relX = nodeF.minX - winF.minX
        return relX >= -8 && relX <= 160 && nodeF.width <= 400 && nodeF.height <= 96
    }

    private func evaluateCandidateRow(
        _ node: Reader.Node,
        role: String,
        prefetched: (String?, String?, String?)? = nil,
        windowChatTitle: String
    ) -> SidebarConversationItem<Reader.Node>? {
        let directTitle = prefetched?.0 ?? reader.title(of: node)
        let directDesc = prefetched?.1 ?? reader.description(of: node)
        let directVal = prefetched?.2 ?? reader.value(of: node)
        let directId = reader.identifier(of: node)

        for direct in [directTitle, directDesc] {
            if let cleaned = direct.map(ConversationTitleMatcher.cleanSidebarTitle),
               !cleaned.isEmpty,
               staticSidebarChromeLabels.contains(cleaned.lowercased()) {
                return nil
            }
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

        let directKids = reader.children(of: node)
        if role == "AXGroup" && directKids.count > 5 {
            return nil
        }

        if !directKids.isEmpty {
            var childBudget = 10
            func inspectDirectAndShallow(_ children: [Reader.Node], depth: Int) {
                guard depth <= 2, childBudget > 0 else { return }
                for child in children {
                    guard childBudget > 0 else { return }
                    childBudget -= 1

                    let cRole = reader.role(of: child) ?? ""
                    if cRole == "AXWebArea" || cRole == "AXRow" || cRole == "AXCell" || cRole == "AXOutline" || cRole == "AXTable" || cRole == "AXScrollArea" {
                        childRowsCount += 1
                        continue
                    }

                    let cTitle = reader.title(of: child)
                    let cDesc = reader.description(of: child)
                    let cVal = reader.value(of: child)
                    let cId = reader.identifier(of: child)

                    if cRole == "AXButton", reader.isEnabled(child) {
                        let lbl = (cTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap({ $0.isEmpty ? nil : $0 })
                            ?? (cDesc?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap({ $0.isEmpty ? nil : $0 })
                            ?? ""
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

                    if depth < 2 && (cRole == "AXGroup" || cRole == "AXButton") {
                        inspectDirectAndShallow(reader.children(of: child), depth: depth + 1)
                    }
                }
            }
            inspectDirectAndShallow(directKids, depth: 1)
        }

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
              !staticSidebarChromeLabels.contains(cleanTitle.lowercased()),
              !ConversationTitleMatcher.isChatTranscriptBoilerplate(cleanTitle) else {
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

        guard (hasFlag || isSelected || role != "AXGroup" || directTitle != nil || directDesc != nil)
              && !cleanTitle.contains("\n") && cleanTitle.count <= 90 else {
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
