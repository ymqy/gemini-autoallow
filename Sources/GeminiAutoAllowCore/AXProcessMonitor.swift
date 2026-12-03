import AppKit
import ApplicationServices
import Dispatch
import Foundation

/// Zero-polling AXObserver + NSWorkspace process & Mission Control Space lifecycle manager.
/// - Runs all AX IPC off the main thread on `workQueue` with a 0.75s messaging timeout so the
///   Menu Bar UI (`@MainActor`) never blocks even when Gemini's WebView is busy hydrating.
/// - Caches known `AXWindow` references across Mission Control Space switches so
///   background/off-Space windows remain scannable when `kAXWindowsAttribute` returns `[]`.
public final class AXProcessMonitor {
    public struct Config: Sendable {
        public var bundleID: String?
        public var appName: String?
        public var enhanceAccessibility: Bool
        public var containerDepth: Int
        public var containerBudget: Int
        public var messagingTimeoutSeconds: Float

        public init(
            bundleID: String? = defaultGeminiBundleID,
            appName: String? = defaultGeminiAppName,
            enhanceAccessibility: Bool = false,
            containerDepth: Int = 3,
            containerBudget: Int = 80,
            messagingTimeoutSeconds: Float = 0.75
        ) {
            self.bundleID = bundleID
            self.appName = appName
            self.enhanceAccessibility = enhanceAccessibility
            self.containerDepth = containerDepth
            self.containerBudget = containerBudget
            self.messagingTimeoutSeconds = messagingTimeoutSeconds
        }
    }

    public let config: Config
    private let logger: SyncLogger
    private let workQueue: DispatchQueue
    private let onAttach: ((pid_t, AXUIElement) -> Void)?
    private let onDetach: ((pid_t) -> Void)?
    private let onSpaceChange: (() -> Void)?
    private let onNotification: (pid_t, String, AXUIElement) -> Void

    private let pidLock = NSLock()
    private var _currentPID: pid_t?
    private var _currentAppElement: AXUIElement?

    private var observer: AXObserver?
    private var registeredNodes = Set<AXNodeRef>()
    private var containerScannedWindows = Set<AXNodeRef>()
    private var trackedWindows = Set<AXNodeRef>()
    private var fallbackContainers = Set<AXNodeRef>()
    private var workspaceTokens: [NSObjectProtocol] = []

    // Focus-change notifications intentionally omitted: Gemini does not auto-focus Allow,
    // and skipping focus events eliminates >60% of keystroke/click wakeups.
    private static let appNotifications: [String] = [
        kAXWindowCreatedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXFocusedWindowChangedNotification as String,
    ]

    private static let windowNotifications: [String] = [
        kAXLayoutChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
    ]

    private static let containerNotifications: [String] = [
        kAXLayoutChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
    ]

    public init(
        config: Config = Config(),
        logger: SyncLogger,
        workQueue: DispatchQueue = DispatchQueue(label: "io.local.gemini-autoallow.monitor", qos: .utility),
        onAttach: ((pid_t, AXUIElement) -> Void)? = nil,
        onDetach: ((pid_t) -> Void)? = nil,
        onSpaceChange: (() -> Void)? = nil,
        onNotification: @escaping (pid_t, String, AXUIElement) -> Void
    ) {
        self.config = config
        self.logger = logger
        self.workQueue = workQueue
        self.onAttach = onAttach
        self.onDetach = onDetach
        self.onSpaceChange = onSpaceChange
        self.onNotification = onNotification
    }

    deinit {
        stop()
    }

    public var attachedAppElement: AXUIElement? {
        pidLock.lock()
        defer { pidLock.unlock() }
        return _currentAppElement
    }

    public var attachedPID: pid_t? {
        pidLock.lock()
        defer { pidLock.unlock() }
        return _currentPID
    }

    public func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.subscribeWorkspaceLifecycleOnMain()
            let matchingApp = findRunningApp(bundleID: self.config.bundleID, name: self.config.appName)
            let pid = matchingApp?.processIdentifier
            let bundle = matchingApp?.bundleIdentifier
            self.workQueue.async { [weak self] in
                guard let self else { return }
                if let pid {
                    self.attachOnWorkQueue(pid: pid, bundleIdentifier: bundle)
                } else {
                    let targetDesc = self.config.bundleID ?? self.config.appName ?? "target"
                    self.logger.info("waiting for \(targetDesc) to launch (0% CPU idle)")
                }
            }
        }
    }

    public func stop() {
        let tokens = workspaceTokens
        workspaceTokens.removeAll()
        if !tokens.isEmpty {
            DispatchQueue.main.async {
                let nc = NSWorkspace.shared.notificationCenter
                for token in tokens {
                    nc.removeObserver(token)
                }
            }
        }
        workQueue.async { [weak self] in
            self?.detachOnWorkQueue()
        }
    }

    /// Must be called on `workQueue`. Returns scannable window/container roots across BOTH
    /// active and inactive Mission Control Spaces without redundant tree re-registration.
    public func activeAndOffSpaceScanRoots(refreshWindows: Bool = false) -> [AXUIElement] {
        guard let appEl = attachedAppElement else { return [] }

        if refreshWindows || trackedWindows.isEmpty {
            for win in axAllDiscoverableWindows(of: appEl) {
                registerWindowTreeOnWorkQueue(win)
            }
        }

        trackedWindows = trackedWindows.filter { axIsElementValid($0.element) }
        if !trackedWindows.isEmpty {
            var standardWindows: [AXUIElement] = []
            var otherWindows: [AXUIElement] = []

            var orderedCandidates: [AXUIElement] = []
            var seen = Set<AXNodeRef>()
            for win in axWindows(appEl) {
                if seen.insert(AXNodeRef(win)).inserted {
                    orderedCandidates.append(win)
                }
            }
            for ref in trackedWindows where seen.insert(ref).inserted {
                orderedCandidates.append(ref.element)
            }

            for win in orderedCandidates {
                let subrole = axString(win, kAXSubroleAttribute as String) ?? ""
                if subrole == "AXStandardWindow" || subrole.isEmpty {
                    standardWindows.append(win)
                } else {
                    otherWindows.append(win)
                }
            }
            return standardWindows.isEmpty ? otherWindows : standardWindows
        }

        fallbackContainers = fallbackContainers.filter { axIsElementValid($0.element) }
        return fallbackContainers.map(\.element)
    }

    // MARK: - Main-thread Workspace hooks (0 AX IPC on main thread)

    private func subscribeWorkspaceLifecycleOnMain() {
        guard workspaceTokens.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter

        let launchToken = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  self.matchesTarget(app) else { return }
            let pid = app.processIdentifier
            let bundle = app.bundleIdentifier
            self.workQueue.async { [weak self] in
                self?.attachOnWorkQueue(pid: pid, bundleIdentifier: bundle)
            }
        }

        let terminateToken = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == self.attachedPID else { return }
            let oldPID = app.processIdentifier
            let replacement = findRunningApp(bundleID: self.config.bundleID, name: self.config.appName)
            let nextPID = replacement?.processIdentifier
            let nextBundle = replacement?.bundleIdentifier
            self.workQueue.async { [weak self] in
                guard let self else { return }
                self.detachOnWorkQueue()
                self.logger.info("target pid=\(oldPID) terminated; waiting for relaunch")
                if let nextPID {
                    self.attachOnWorkQueue(pid: nextPID, bundleIdentifier: nextBundle)
                }
            }
        }

        let spaceToken = nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.workQueue.async { [weak self] in
                guard let self, let appEl = self.attachedAppElement else { return }
                for win in axAllDiscoverableWindows(of: appEl) {
                    self.registerWindowTreeOnWorkQueue(win)
                }
                self.onSpaceChange?()
            }
        }

        workspaceTokens = [launchToken, terminateToken, spaceToken]
    }

    private func matchesTarget(_ app: NSRunningApplication) -> Bool {
        guard app.activationPolicy == .regular else { return false }
        if let bundleID = config.bundleID, !bundleID.isEmpty {
            if app.bundleIdentifier == bundleID { return true }
        }
        if let name = config.appName, !name.isEmpty, config.bundleID == nil {
            return app.localizedName == name
        }
        return false
    }

    // MARK: - Background Worker Queue AX Operations

    private func attachOnWorkQueue(pid: pid_t, bundleIdentifier: String?) {
        if attachedPID == pid, observer != nil { return }
        detachOnWorkQueue()

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, config.messagingTimeoutSeconds)

        // Callback executes on CFRunLoopGetMain() in ~2 microseconds with ZERO AX IPC calls,
        // immediately handing the element reference to `workQueue`.
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<AXProcessMonitor>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            let nodeRef = AXNodeRef(element)
            monitor.workQueue.async { [weak monitor] in
                monitor?.handleAXCallbackOnWorkQueue(nodeRef: nodeRef, notification: notifName)
            }
        }

        var createdObserver: AXObserver?
        let err = AXObserverCreate(pid, callback, &createdObserver)
        guard err == .success, let createdObserver else {
            logger.error("AXObserverCreate failed for pid=\(pid) error=\(err.rawValue)")
            return
        }

        pidLock.lock()
        _currentPID = pid
        _currentAppElement = appElement
        pidLock.unlock()
        observer = createdObserver

        if config.enhanceAccessibility {
            let enhErr = setEnhancedUserInterface(appElement, true)
            logger.info("set AXEnhancedUserInterface=true on pid=\(pid) -> \(enhErr.rawValue)")
        }

        _ = registerIfNeededOnWorkQueue(appElement, notifications: Self.appNotifications)
        for window in axAllDiscoverableWindows(of: appElement) {
            registerWindowTreeOnWorkQueue(window)
        }

        let source = AXObserverGetRunLoopSource(createdObserver)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)

        logger.info(
            "attached pid=\(pid) bundle=\(bundleIdentifier ?? "?") trackedWindows=\(trackedWindows.count) watchedNodes=\(registeredNodes.count)"
        )
        onAttach?(pid, appElement)
    }

    private func detachOnWorkQueue() {
        let oldPID = attachedPID
        if let observer {
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        observer = nil
        pidLock.lock()
        _currentPID = nil
        _currentAppElement = nil
        pidLock.unlock()
        registeredNodes.removeAll()
        containerScannedWindows.removeAll()
        trackedWindows.removeAll()
        fallbackContainers.removeAll()
        if let oldPID {
            onDetach?(oldPID)
        }
    }

    private func registerWindowTreeOnWorkQueue(_ window: AXUIElement) {
        guard observer != nil else { return }
        let winRef = AXNodeRef(window)
        trackedWindows.insert(winRef)
        _ = registerIfNeededOnWorkQueue(window, notifications: Self.windowNotifications)

        // Walk a window's top container hierarchy AT MOST ONCE instead of on every layout event!
        guard containerScannedWindows.insert(winRef).inserted else { return }

        var budget = config.containerBudget
        var frontier = [window]
        for _ in 0..<config.containerDepth {
            guard !frontier.isEmpty, budget > 0 else { break }
            var next: [AXUIElement] = []
            for parent in frontier {
                for child in axChildren(parent) {
                    guard budget > 0 else { break }
                    budget -= 1
                    let role = axString(child, kAXRoleAttribute as String) ?? ""
                    let subrole = axString(child, kAXSubroleAttribute as String) ?? ""
                    if role == "AXGroup" || role == "AXScrollArea" || role == "AXWebArea" || role == "AXSplitGroup" || subrole == "AXHostingView" {
                        _ = registerIfNeededOnWorkQueue(child, notifications: Self.containerNotifications)
                        next.append(child)
                    }
                }
            }
            frontier = next
        }
    }

    @discardableResult
    private func registerIfNeededOnWorkQueue(_ element: AXUIElement, notifications: [String]) -> Int {
        guard let observer else { return 0 }
        let ref = AXNodeRef(element)
        guard registeredNodes.insert(ref).inserted else {
            return 0
        }

        AXUIElementSetMessagingTimeout(element, config.messagingTimeoutSeconds)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var added = 0
        for name in notifications {
            let error = AXObserverAddNotification(observer, element, name as CFString, refcon)
            switch error {
            case .success, .notificationAlreadyRegistered:
                added += 1
            default:
                // Transient invalidUIElement (-25201) or unsupported (-25206) during SwiftUI diffs is expected.
                break
            }
        }
        return added
    }

    private func handleAXCallbackOnWorkQueue(nodeRef: AXNodeRef, notification: String) {
        guard let pid = attachedPID else { return }
        let element = nodeRef.element

        if notification == (kAXUIElementDestroyedNotification as String) {
            registeredNodes.remove(nodeRef)
            containerScannedWindows.remove(nodeRef)
            trackedWindows.remove(nodeRef)
            fallbackContainers.remove(nodeRef)
            return
        }

        if notification == (kAXWindowCreatedNotification as String)
            || notification == (kAXMainWindowChangedNotification as String)
            || notification == (kAXFocusedWindowChangedNotification as String),
           let appEl = attachedAppElement {
            for win in axAllDiscoverableWindows(of: appEl) {
                registerWindowTreeOnWorkQueue(win)
            }
        } else if trackedWindows.isEmpty {
            // Only pay parent-walk IPC cost if Gemini started off-Space and we have 0 cached windows yet.
            if let win = axEnclosingWindow(of: element) {
                registerWindowTreeOnWorkQueue(win)
            } else {
                let role = axString(element, kAXRoleAttribute as String) ?? ""
                let subrole = axString(element, kAXSubroleAttribute as String) ?? ""
                if subrole == "AXHostingView" || role == "AXWebArea" || role == "AXScrollArea" {
                    fallbackContainers.insert(nodeRef)
                    _ = registerIfNeededOnWorkQueue(element, notifications: Self.containerNotifications)
                }
            }
        }

        onNotification(pid, notification, element)
    }
}
