import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation

// MARK: - Abstract tree reader for deterministic unit testing

public protocol AXTreeReading {
    associatedtype Node: Equatable
    func role(of node: Node) -> String?
    func subrole(of node: Node) -> String?
    func title(of node: Node) -> String?
    func description(of node: Node) -> String?
    func value(of node: Node) -> String?
    func identifier(of node: Node) -> String?
    func isEnabled(_ node: Node) -> Bool
    func isSelected(_ node: Node) -> Bool
    func frame(of node: Node) -> CGRect?
    func parent(of node: Node) -> Node?
    func children(of node: Node) -> [Node]
}

public extension AXTreeReading {
    func identifier(of node: Node) -> String? { nil }
    func isSelected(_ node: Node) -> Bool { false }
    func frame(of node: Node) -> CGRect? { nil }

    func label(of node: Node) -> String? {
        if let t = title(of: node)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if let d = description(of: node)?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
            return d
        }
        return nil
    }
}

public struct LiveAXTreeReader: AXTreeReading {
    public typealias Node = AXNodeRef

    public init() {}

    public func role(of node: AXNodeRef) -> String? {
        axString(node.element, kAXRoleAttribute as String)
    }

    public func subrole(of node: AXNodeRef) -> String? {
        axString(node.element, kAXSubroleAttribute as String)
    }

    public func title(of node: AXNodeRef) -> String? {
        axString(node.element, kAXTitleAttribute as String)
    }

    public func description(of node: AXNodeRef) -> String? {
        axString(node.element, kAXDescriptionAttribute as String)
    }

    public func value(of node: AXNodeRef) -> String? {
        axString(node.element, kAXValueAttribute as String)
    }

    public func identifier(of node: AXNodeRef) -> String? {
        axString(node.element, kAXIdentifierAttribute as String)
    }

    public func isEnabled(_ node: AXNodeRef) -> Bool {
        axBool(node.element, kAXEnabledAttribute as String) ?? true
    }

    public func isSelected(_ node: AXNodeRef) -> Bool {
        axBool(node.element, kAXSelectedAttribute as String) ?? false
    }

    public func frame(of node: AXNodeRef) -> CGRect? {
        axFrame(node.element)
    }

    public func parent(of node: AXNodeRef) -> AXNodeRef? {
        axParent(node.element).map(AXNodeRef.init)
    }

    public func children(of node: AXNodeRef) -> [AXNodeRef] {
        axChildren(node.element).map(AXNodeRef.init)
    }
}

// MARK: - Card candidate & scanner configuration

public struct ScanConfig: Sendable {
    public var nodeBudget: Int
    public var maxDepth: Int
    public var cardContextBudget: Int
    public var requirePairedDenyButton: Bool

    public init(
        nodeBudget: Int = 600,
        maxDepth: Int = 24,
        cardContextBudget: Int = 90,
        requirePairedDenyButton: Bool = true
    ) {
        self.nodeBudget = nodeBudget
        self.maxDepth = maxDepth
        self.cardContextBudget = cardContextBudget
        self.requirePairedDenyButton = requirePairedDenyButton
    }
}

public struct ApprovalCardCandidate<Node: Equatable> {
    public let allowButton: Node
    public let buttonLabel: String
    public let hasPairedDeny: Bool
    public let extractedTexts: [String]
    public let commandText: String
    public let fingerprint: String
    public let visitedNodes: Int

    public init(
        allowButton: Node,
        buttonLabel: String,
        hasPairedDeny: Bool,
        extractedTexts: [String],
        commandText: String,
        fingerprint: String,
        visitedNodes: Int
    ) {
        self.allowButton = allowButton
        self.buttonLabel = buttonLabel
        self.hasPairedDeny = hasPairedDeny
        self.extractedTexts = extractedTexts
        self.commandText = commandText
        self.fingerprint = fingerprint
        self.visitedNodes = visitedNodes
    }
}

public enum ButtonKind {
    private static let leadingDecoratorScalars: Set<Unicode.Scalar> = [
        "✓", "✔", "☑", "✅", "√", "•", "∙",
    ]

    private static func isLeadingIconOrFormattingScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return true }
        if leadingDecoratorScalars.contains(scalar) { return true }
        let v = scalar.value
        // macOS SF Symbols (Private Use Areas) + Variation Selectors + Zero-Width formatting
        if (0xE000...0xF8FF).contains(v)
            || (0xF0000...0xFFFFD).contains(v)
            || (0x100000...0x10FFFD).contains(v)
            || (0xFE00...0xFE0F).contains(v)
            || (0x200B...0x200D).contains(v)
            || v == 0xFEFF {
            return true
        }
        return false
    }

    /// Normalizes curly apostrophes (`’` -> `'`) and strips leading icon checkmarks / SF Symbols (`"✓ 始终允许"` -> `"始终允许"`).
    public static func normalizeLabel(_ raw: String) -> String {
        let unified = raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        var scalars = unified.unicodeScalars
        while let first = scalars.first, isLeadingIconOrFormattingScalar(first) {
            scalars.removeFirst()
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Priority ranking when multiple allow buttons appear on the same card (e.g. `[不允许, 允许一次, ✓ 始终允许]`):
    /// - `3`: Always allow (`始终允许` / `Always allow`) — HIGHEST PRIORITY
    /// - `2`: Standard allow (`允许` / `Allow`)
    /// - `1`: Allow once (`允许一次` / `Allow once`)
    /// - `0`: Not an allow button
    public static func allowPriority(_ raw: String) -> Int {
        let norm = normalizeLabel(raw)
        guard !norm.isEmpty else { return 0 }

        if matchesActionPrefix(
            norm,
            englishPhrases: ["always allow"],
            localizedExact: ["始终允许", "始終允許", "总是允许", "總是允許"]
        ) {
            return 3
        }

        if matchesActionPrefix(
            norm,
            englishPhrases: ["allow once"],
            localizedExact: ["允许一次", "允許一次"]
        ) {
            return 1
        }

        if matchesActionPrefix(
            norm,
            englishPhrases: ["allow"],
            localizedExact: ["允许", "允許"]
        ) {
            return 2
        }

        return 0
    }

    public static func isAlwaysAllowLabel(_ raw: String) -> Bool {
        allowPriority(raw) == 3
    }

    public static func isAllowLabel(_ raw: String) -> Bool {
        allowPriority(raw) > 0
    }

    public static func isDenyLabel(_ raw: String) -> Bool {
        let norm = normalizeLabel(raw)
        guard !norm.isEmpty else { return false }
        return matchesActionPrefix(
            norm,
            englishPhrases: ["deny", "reject", "cancel", "don't allow", "do not allow", "decline", "never allow"],
            localizedExact: ["不允许", "不允許", "拒绝", "拒絕", "取消"]
        )
    }

    private static func matchesActionPrefix(
        _ normalized: String,
        englishPhrases: [String],
        localizedExact: [String]
    ) -> Bool {
        for word in localizedExact {
            if normalized == word
                || normalized.hasPrefix(word + ",")
                || normalized.hasPrefix(word + "，")
                || normalized.hasPrefix(word + " ") {
                return true
            }
        }
        let lower = normalized.lowercased()
        for phrase in englishPhrases {
            guard lower.hasPrefix(phrase) else { continue }
            if lower.count == phrase.count { return true }
            let nextIdx = lower.index(lower.startIndex, offsetBy: phrase.count)
            let nextChar = lower[nextIdx]
            if !nextChar.isLetter && !nextChar.isNumber {
                return true
            }
        }
        return false
    }
}

private let skippedAXRoles: Set<String> = [
    "AXMenuBar",
    "AXMenu",
    "AXToolbar",
    "AXScrollBar",
    "AXImage",
]

private let boundaryContainerAXRoles: Set<String> = [
    "AXWindow",
    "AXApplication",
    "AXScrollArea",
    "AXWebArea",
    "AXSplitGroup",
]

public struct CardScanner<Reader: AXTreeReading> {
    private let reader: Reader
    private let config: ScanConfig

    public init(reader: Reader, config: ScanConfig = ScanConfig()) {
        self.reader = reader
        self.config = config
    }

    public func scanWindow(_ window: Reader.Node) -> ApprovalCardCandidate<Reader.Node>? {
        let windowTitle = reader.title(of: window) ?? ""
        var remainingBudget = config.nodeBudget
        var visited = 0

        var stack: [(Reader.Node, Int)] = [(window, 0)]

        while let (node, depth) = stack.popLast(), remainingBudget > 0 {
            remainingBudget -= 1
            visited += 1

            let role = reader.role(of: node) ?? ""
            if skippedAXRoles.contains(role) {
                continue
            }

            if role == (kAXButtonRole as String),
               reader.isEnabled(node),
               let label = effectiveButtonLabel(node),
               ButtonKind.isAllowLabel(label) {
                let context = inspectCardContext(around: node, initialLabel: label)
                if !config.requirePairedDenyButton || context.hasDeny {
                    let joined = context.texts.joined(separator: "\n")
                    let digestInput = "\(windowTitle)|\(ButtonKind.normalizeLabel(context.bestLabel))|\(joined)"
                    let hash = SHA256.hash(data: Data(digestInput.utf8))
                        .prefix(8)
                        .map { String(format: "%02x", $0) }
                        .joined()
                    return ApprovalCardCandidate(
                        allowButton: context.bestButton,
                        buttonLabel: context.bestLabel,
                        hasPairedDeny: context.hasDeny,
                        extractedTexts: context.texts,
                        commandText: joined,
                        fingerprint: hash,
                        visitedNodes: visited
                    )
                }
            }

            guard depth < config.maxDepth else { continue }
            let kids = reader.children(of: node)
            for child in kids {
                stack.append((child, depth + 1))
            }
        }

        return nil
    }

    /// Resolves a button's readable label from `title` / `description` / `value`, falling back to
    /// shallow child `AXStaticText` nodes when SwiftUI/WebKit renders `[AXImage("✓"), AXStaticText("始终允许")]`.
    private func effectiveButtonLabel(_ button: Reader.Node) -> String? {
        for raw in [reader.title(of: button), reader.description(of: button), reader.value(of: button)] {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty,
               !ButtonKind.normalizeLabel(trimmed).isEmpty {
                return trimmed
            }
        }

        let kids = reader.children(of: button)
        guard !kids.isEmpty, kids.count <= 4 else { return nil }
        var parts: [String] = []
        for child in kids {
            let cRole = reader.role(of: child) ?? ""
            if cRole == "AXImage" { continue }
            for raw in [reader.value(of: child), reader.title(of: child), reader.description(of: child)] {
                if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmed.isEmpty,
                   !ButtonKind.normalizeLabel(trimmed).isEmpty {
                    parts.append(trimmed)
                    break
                }
            }
        }
        let combined = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? nil : combined
    }

    private func inspectCardContext(
        around initialAllowButton: Reader.Node,
        initialLabel: String
    ) -> (bestButton: Reader.Node, bestLabel: String, hasDeny: Bool, texts: [String]) {
        var cardRoot = initialAllowButton
        var current = initialAllowButton

        for _ in 0..<5 {
            guard let parent = reader.parent(of: current) else { break }
            let pRole = reader.role(of: parent) ?? ""
            let pSubrole = reader.subrole(of: parent) ?? ""
            if boundaryContainerAXRoles.contains(pRole) || pSubrole == "AXHostingView" {
                break
            }
            let siblings = reader.children(of: parent)
            if siblings.count > 24 {
                break
            }
            cardRoot = parent
            current = parent
        }

        var budget = config.cardContextBudget
        var hasDeny = false
        var bestButton = initialAllowButton
        var bestLabel = initialLabel
        var bestPriority = ButtonKind.allowPriority(initialLabel)
        var texts: [String] = []
        var seen = Set<String>()

        func collect(_ node: Reader.Node) {
            guard budget > 0 else { return }
            budget -= 1

            let role = reader.role(of: node) ?? ""
            if role == (kAXButtonRole as String) {
                if let label = effectiveButtonLabel(node) {
                    if ButtonKind.isDenyLabel(label) {
                        hasDeny = true
                        return
                    }
                    let prio = ButtonKind.allowPriority(label)
                    if prio > 0 {
                        if reader.isEnabled(node) && prio > bestPriority {
                            bestPriority = prio
                            bestButton = node
                            bestLabel = label
                        }
                        return
                    }
                }
            }

            for candidate in [reader.value(of: node), reader.title(of: node), reader.description(of: node)] {
                guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty,
                      !ButtonKind.normalizeLabel(trimmed).isEmpty,
                      !ButtonKind.isAllowLabel(trimmed),
                      !ButtonKind.isDenyLabel(trimmed) else {
                    continue
                }
                if seen.insert(trimmed).inserted {
                    texts.append(trimmed)
                }
            }

            for child in reader.children(of: node) {
                collect(child)
            }
        }

        collect(cardRoot)
        return (bestButton, bestLabel, hasDeny, texts)
    }
}
