import AppKit
import ApplicationServices
import Darwin
import Foundation

public let defaultGeminiBundleID = "com.google.GeminiMacOS"
public let defaultGeminiAppName = "Gemini"

public func realUserHomeDirectory() -> URL {
    if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
        return URL(fileURLWithPath: String(cString: dirPtr), isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
}

// MARK: - Process discovery

public func findRunningApp(
    bundleID: String? = defaultGeminiBundleID,
    name: String? = defaultGeminiAppName
) -> NSRunningApplication? {
    let regularApps = NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular && !$0.isTerminated
    }
    if let bundleID, !bundleID.isEmpty,
       let matched = regularApps.first(where: { $0.bundleIdentifier == bundleID }) {
        return matched
    }
    if let name, !name.isEmpty {
        return regularApps.first(where: { $0.localizedName == name })
    }
    return nil
}

// MARK: - Hashable AXUIElement wrapper for observer deduplication

public struct AXNodeRef: Hashable, @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }

    public static func == (lhs: AXNodeRef, rhs: AXNodeRef) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

// MARK: - Safe CF type conversion & single-node attribute reads

public func asAXElement(_ object: AnyObject?) -> AXUIElement? {
    guard let object, CFGetTypeID(object) == AXUIElementGetTypeID() else {
        return nil
    }
    return unsafeBitCast(object, to: AXUIElement.self)
}

public func axCopy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    return error == .success ? value : nil
}

public func axElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    asAXElement(axCopy(element, attribute))
}

public func axIsElementValid(_ element: AXUIElement) -> Bool {
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as String as CFString, &value)
    return error != .invalidUIElement && error != .cannotComplete
}

public func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    guard let value = axCopy(element, attribute) else { return nil }
    if let string = value as? String { return string }
    if let attributed = value as? NSAttributedString { return attributed.string }
    if let number = value as? NSNumber { return "\(number)" }
    return nil
}

public func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    guard let value = axCopy(element, attribute) else { return nil }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

public func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let posObj = axCopy(element, kAXPositionAttribute as String),
          let sizeObj = axCopy(element, kAXSizeAttribute as String),
          CFGetTypeID(posObj) == AXValueGetTypeID(),
          CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
        return nil
    }
    let posVal = unsafeBitCast(posObj, to: AXValue.self)
    let sizeVal = unsafeBitCast(sizeObj, to: AXValue.self)
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(posVal, .cgPoint, &pt),
          AXValueGetValue(sizeVal, .cgSize, &sz) else {
        return nil
    }
    return CGRect(origin: pt, size: sz)
}

public func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    guard let raw = axCopy(element, kAXChildrenAttribute as String) as? [AnyObject] else {
        return []
    }
    return raw.compactMap(asAXElement)
}

public func axWindows(_ element: AXUIElement) -> [AXUIElement] {
    guard let raw = axCopy(element, kAXWindowsAttribute as String) as? [AnyObject] else {
        return []
    }
    return raw.compactMap(asAXElement)
}

/// Discovers windows using all standard AX application attributes (`AXWindows`,
/// `AXMainWindow`, `AXFocusedWindow`, and `AXChildren` with role `AXWindow`) so
/// windows remain reachable even when `kAXWindowsAttribute` omits off-Space windows.
public func axAllDiscoverableWindows(of appElement: AXUIElement) -> [AXUIElement] {
    var ordered: [AXUIElement] = []
    var seen = Set<AXNodeRef>()

    func add(_ candidate: AXUIElement?) {
        guard let candidate else { return }
        if seen.insert(AXNodeRef(candidate)).inserted {
            ordered.append(candidate)
        }
    }

    for win in axWindows(appElement) {
        add(win)
    }
    add(axElement(appElement, kAXMainWindowAttribute as String))
    add(axElement(appElement, kAXFocusedWindowAttribute as String))
    for child in axChildren(appElement) {
        if axString(child, kAXRoleAttribute as String) == (kAXWindowRole as String) {
            add(child)
        }
    }
    return ordered
}

/// Climbs parent links from an event node (such as an off-Space `AXHostingView`)
/// to recover its enclosing `AXWindow`.
public func axEnclosingWindow(of element: AXUIElement, maxHops: Int = 24) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<maxHops {
        guard let node = current else { return nil }
        if axString(node, kAXRoleAttribute as String) == (kAXWindowRole as String) {
            return node
        }
        current = axParent(node)
    }
    return nil
}

public func axParent(_ element: AXUIElement) -> AXUIElement? {
    asAXElement(axCopy(element, kAXParentAttribute as String))
}

public func axActionNames(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    let error = AXUIElementCopyActionNames(element, &names)
    guard error == .success, let list = names as? [String] else { return [] }
    return list
}

@discardableResult
public func axPerformPress(_ element: AXUIElement) -> AXError {
    AXUIElementPerformAction(element, kAXPressAction as CFString)
}

public func axIsAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
    var settable = DarwinBoolean(false)
    let err = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
    return err == .success && settable.boolValue
}

/// Background-safe activation for SwiftUI / NSOutlineView sidebar rows (`SidebarListStyleModifier`).
/// Handles controls that expose `AXPress` directly, on a child/ancestor, OR via `AXSelected` / `AXSelectedRows`
/// when `AXPress` returns `-25205` (`kAXErrorActionUnsupported`).
public func axActivateSidebarRow(_ element: AXUIElement) -> (ok: Bool, detail: String) {
    let directActions = axActionNames(element)
    var swiftUICellDispatched = false
    for action in [kAXPressAction as String, kAXPickAction as String, kAXConfirmAction as String] where directActions.contains(action) {
        let err = AXUIElementPerformAction(element, action as CFString)
        if err == .success {
            return (true, "\(action)(self)")
        }
        if action == (kAXPressAction as String) && err == .actionUnsupported {
            swiftUICellDispatched = true
        }
    }

    var childBudget = 16
    func tryDescendants(_ current: AXUIElement, depth: Int) -> String? {
        guard depth <= 3, childBudget > 0 else { return nil }
        for child in axChildren(current) {
            guard childBudget > 0 else { break }
            childBudget -= 1
            let lbl = (nodeLabel(child) ?? "").lowercased()
            if lbl == "more" || lbl == "更多" || lbl.contains("menu") {
                continue
            }
            let actions = axActionNames(child)
            for action in [kAXPressAction as String, kAXPickAction as String, kAXConfirmAction as String] where actions.contains(action) {
                if AXUIElementPerformAction(child, action as CFString) == .success {
                    return "\(action)(child)"
                }
            }
            if let hit = tryDescendants(child, depth: depth + 1) {
                return hit
            }
        }
        return nil
    }
    if let hit = tryDescendants(element, depth: 1) {
        return (true, hit)
    }

    var enclosingRow: AXUIElement? = (axString(element, kAXRoleAttribute as String) == (kAXRowRole as String)) ? element : nil
    var enclosingOutline: AXUIElement?
    var cursor: AXUIElement? = element
    for _ in 0..<6 {
        guard let parent = cursor.flatMap(axParent) else { break }
        let pRole = axString(parent, kAXRoleAttribute as String) ?? ""
        if pRole == (kAXWindowRole as String) || pRole == "AXSplitGroup" || pRole == "AXApplication" {
            break
        }
        if pRole == (kAXRowRole as String) && enclosingRow == nil {
            enclosingRow = parent
        }
        if pRole == (kAXOutlineRole as String) || pRole == (kAXTableRole as String) || pRole == "AXList" {
            enclosingOutline = parent
            break
        }
        if enclosingRow == nil {
            let pActions = axActionNames(parent)
            if pActions.contains(kAXPressAction as String),
               AXUIElementPerformAction(parent, kAXPressAction as CFString) == .success {
                return (true, "AXPress(parent:\(pRole))")
            }
        }
        cursor = parent
    }

    let rowCandidate = enclosingRow ?? element
    if let outline = enclosingOutline,
       axIsAttributeSettable(outline, kAXSelectedRowsAttribute as String) {
        let rowsArray = [rowCandidate] as CFArray
        if AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, rowsArray) == .success {
            _ = AXUIElementSetAttributeValue(rowCandidate, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            return (true, "AXSelectedRows(outline)")
        }
    }
    if axIsAttributeSettable(rowCandidate, kAXSelectedAttribute as String),
       AXUIElementSetAttributeValue(rowCandidate, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
        return (true, "AXSelected(row)")
    }
    if axIsAttributeSettable(element, kAXSelectedAttribute as String),
       AXUIElementSetAttributeValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
        return (true, "AXSelected(self)")
    }

    let excludedActions: Set<String> = ["AXShowMenu", "AXScrollToVisible", "AXDelete", "AXCancel"]
    for target in [element, rowCandidate] {
        for action in axActionNames(target) where !excludedActions.contains(action) {
            if AXUIElementPerformAction(target, action as CFString) == .success {
                return (true, "custom(\(action))")
            }
        }
    }

    let role = axString(element, kAXRoleAttribute as String) ?? "?"
    let pRole = axParent(element).flatMap { axString($0, kAXRoleAttribute as String) } ?? "nil"
    if swiftUICellDispatched && role == (kAXButtonRole as String) && (pRole == "AXCell" || pRole == (kAXRowRole as String)) {
        return (true, "AXPress(swiftui-cell)")
    }
    return (false, "unsupported(role=\(role),actions=\(directActions),parent=\(pRole))")
}

/// Human-readable identity of one node. Never traverses children; safe inside callbacks.
public func describeNode(_ element: AXUIElement) -> String {
    let role = axString(element, kAXRoleAttribute as String) ?? "?"
    let subrole = axString(element, kAXSubroleAttribute as String)
    let title = axString(element, kAXTitleAttribute as String)
    let desc = axString(element, kAXDescriptionAttribute as String)
    let value = axString(element, kAXValueAttribute as String)
    var parts = ["role=\(role)"]
    if let subrole, !subrole.isEmpty { parts.append("subrole=\(subrole)") }
    if let title, !title.isEmpty { parts.append("title=\(q(truncate(title, 80)))") }
    if let desc, !desc.isEmpty { parts.append("desc=\(q(truncate(desc, 80)))") }
    if let value, !value.isEmpty { parts.append("value=\(q(truncate(value, 120)))") }
    return parts.joined(separator: " ")
}

/// The label a user would read on this control (title first, then description).
public func nodeLabel(_ element: AXUIElement) -> String? {
    if let title = axString(element, kAXTitleAttribute as String)?
        .trimmingCharacters(in: .whitespacesAndNewlines),
       !title.isEmpty {
        return title
    }
    if let desc = axString(element, kAXDescriptionAttribute as String)?
        .trimmingCharacters(in: .whitespacesAndNewlines),
       !desc.isEmpty {
        return desc
    }
    return nil
}

public func q(_ text: String) -> String { "\"\(text)\"" }

public func truncate(_ text: String, _ limit: Int) -> String {
    text.count <= limit ? text : String(text.prefix(limit)) + "…"
}

// MARK: - Lazy accessibility tree mode

public func enhancedUserInterface(_ appElement: AXUIElement) -> Bool? {
    axBool(appElement, "AXEnhancedUserInterface")
}

@discardableResult
public func setEnhancedUserInterface(_ appElement: AXUIElement, _ enabled: Bool) -> AXError {
    AXUIElementSetAttributeValue(
        appElement, "AXEnhancedUserInterface" as CFString, enabled as CFTypeRef)
}

// MARK: - Trust

public func isTrustedAXClient(prompt: Bool) -> Bool {
    if prompt {
        let key = "AXTrustedCheckOptionPrompt"
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
    return AXIsProcessTrusted()
}
