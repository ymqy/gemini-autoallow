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
        cardContextBudget: Int = 80,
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
    public static func isAllowLabel(_ raw: String) -> Bool {
        matchesActionPrefix(raw, englishWord: "allow", localizedExact: ["允许", "始终允许"])
    }

    public static func isDenyLabel(_ raw: String) -> Bool {
        matchesActionPrefix(raw, englishWord: "deny", localizedExact: ["拒绝", "取消"])
            || matchesActionPrefix(raw, englishWord: "reject", localizedExact: [])
            || matchesActionPrefix(raw, englishWord: "cancel", localizedExact: [])
    }

    private static func matchesActionPrefix(
        _ raw: String,
        englishWord: String,
        localizedExact: [String]
    ) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for word in localizedExact {
            if trimmed == word || trimmed.hasPrefix(word + ",") || trimmed.hasPrefix(word + "，") || trimmed.hasPrefix(word + " ") {
                return true
            }
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix(englishWord) else { return false }
        if lower.count == englishWord.count { return true }
        let nextIdx = lower.index(lower.startIndex, offsetBy: englishWord.count)
        let nextChar = lower[nextIdx]
        return !nextChar.isLetter && !nextChar.isNumber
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
               let label = reader.label(of: node),
               ButtonKind.isAllowLabel(label) {
                let context = inspectCardContext(around: node)
                if !config.requirePairedDenyButton || context.hasDeny {
                    let joined = context.texts.joined(separator: "\n")
                    let digestInput = "\(windowTitle)|\(label)|\(joined)"
                    let hash = SHA256.hash(data: Data(digestInput.utf8))
                        .prefix(8)
                        .map { String(format: "%02x", $0) }
                        .joined()
                    return ApprovalCardCandidate(
                        allowButton: node,
                        buttonLabel: label,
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

    private func inspectCardContext(around allowButton: Reader.Node) -> (hasDeny: Bool, texts: [String]) {
        var cardRoot = allowButton
        var current = allowButton

        for _ in 0..<4 {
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
        var texts: [String] = []
        var seen = Set<String>()

        func collect(_ node: Reader.Node) {
            guard budget > 0 else { return }
            budget -= 1

            let role = reader.role(of: node) ?? ""
            if role == (kAXButtonRole as String) {
                if let label = reader.label(of: node) {
                    if ButtonKind.isDenyLabel(label) {
                        hasDeny = true
                    }
                    if ButtonKind.isAllowLabel(label) || ButtonKind.isDenyLabel(label) {
                        return
                    }
                }
            }

            for candidate in [reader.value(of: node), reader.title(of: node), reader.description(of: node)] {
                guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty,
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
        return (hasDeny, texts)
    }
}
