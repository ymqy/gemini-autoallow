import AppKit
import ApplicationServices
import Foundation

/// Zero-polling AXObserver + NSWorkspace process & Mission Control Space lifecycle manager.
/// - Attaches automatically when the target app launches or restarts (new PID).
/// - Caches known `AXWindow` references across Mission Control Space switches so
///   background/off-Space windows remain scannable even when `kAXWindowsAttribute` returns `[]`.
/// - Recovers off-Space window/container handles directly from incoming `AXLayoutChanged` nodes.
public final class AXProcessMonitor {
    public struct Config: Sendable {
        public var bundleID: String?
        public var appName: String?
        public var enhanceAccessibility: Bool
        public var containerDepth: Int
        public var containerBudget: Int

        public init(
            bundleID: String? = defaultGeminiBundleID,
            appName: String? = defaultGeminiAppName,
            enhanceAccessibility: Bool = false,
            containerDepth: Int = 3,
            containerBudget: Int = 120
        ) {
            self.bundleID = bundleID
            self.appName = appName
            self.enhanceAccessibility = enhanceAccessibility
            self.containerDepth = containerDepth
            self.containerBudget = containerBudget
        }
    }

    public let config: Config
    private let logger: SyncLogger
    private let onAttach: ((pid_t, AXUIElement) -> Void)?
    private let onDetach: ((pid_t) -> Void)?
    private let onSpaceChange: (() -> Void)?
    private let onNotification: (pid_t, String, AXUIElement) -> Void

    private var currentPID: pid_t?
    private var currentAppElement: AXUIElement?
    private var observer: AXObserver?
    private var registeredNodes = Set<AXNodeRef>()
    private var trackedWindows = Set<AXNodeRef>()
    private var fallbackContainers = Set<AXNodeRef>()
    private var workspaceTokens: [NSObjectProtocol] = []

    private static let appNotifications: [String] = [
        kAXWindowCreatedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXFocusedUIElementChangedNotification as String,
    ]

    private static let windowNotifications: [String] = [
        kAXLayoutChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXFocusedUIElementChangedNotification as String,
    ]

    private static let containerNotifications: [String] = [
        kAXLayoutChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
    ]

    public init(
        config: Config = Config(),
        logger: SyncLogger,
        onAttach: ((pid_t, AXUIElement) -> Void)? = nil,
        onDetach: ((pid_t) -> Void)? = nil,
        onSpaceChange: (() -> Void)? = nil,
        onNotification: @escaping (pid_t, String, AXUIElement) -> Void
    ) {
        self.config = config
        self.logger = logger
        self.onAttach = onAttach
        self.onDetach = onDetach
        self.onSpaceChange = onSpaceChange
        self.onNotification = onNotification
    }

    deinit {
        stop()
    }

    public var attachedAppElement: AXUIElement? {
        currentAppElement
    }

    public var attachedPID: pid_t? {
        currentPID
    }

    public func start() {
        subscribeWorkspaceLifecycle()
        if let app = findRunningApp(bundleID: config.bundleID, name: config.appName) {
            attach(to: app)
        } else {
            let targetDesc = config.bundleID ?? config.appName ?? "target"
            logger.info("waiting for \(targetDesc) to launch (0% CPU idle)")
        }
    }

    public func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
        }
        workspaceTokens.removeAll()
        detachCurrent()
    }

    /// Returns all scannable window/container roots across BOTH the current Space
    /// and any inactive Mission Control Spaces (e.g. while watching fullscreen video).
    public func activeAndOffSpaceScanRoots() -> [AXUIElement] {
        guard let appEl = currentAppElement else { return [] }

        // 1. Refresh from any currently discoverable windows on the app element.
        for win in axAllDiscoverableWindows(of: appEl) {
            registerWindowTree(win)
        }

        // 2. Prune closed/destroyed window handles while preserving off-Space live windows.
        trackedWindows = trackedWindows.filter { axIsElementValid($0.element) }
        if !trackedWindows.isEmpty {
            // Put active-space windows first, followed by cached off-Space windows.
            var ordered: [AXUIElement] = []
            var seen = Set<AXNodeRef>()
            for win in axWindows(appEl) {
                let ref = AXNodeRef(win)
                if seen.insert(ref).inserted {
                    ordered.append(win)
                }
            }
            for ref in trackedWindows where seen.insert(ref).inserted {
                ordered.append(ref.element)
            }
            return ordered
        }

        // 3. Fallback: if Gemini started on another Space and only container notifications
        // arrived before any AXWindow was directly seen, scan live container roots directly.
        fallbackContainers = fallbackContainers.filter { axIsElementValid($0.element) }
        return fallbackContainers.map(\.element)
    }

    public func registerWindowTree(_ window: AXUIElement) {
        guard observer != nil else { return }
        trackedWindows.insert(AXNodeRef(window))
        _ = registerIfNeeded(window, notifications: Self.windowNotifications)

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
                        _ = registerIfNeeded(child, notifications: Self.containerNotifications)
                        next.append(child)
                    }
                }
            }
            frontier = next
        }
    }

    // MARK: - Internal lifecycle

    private func subscribeWorkspaceLifecycle() {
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
            self.attach(to: app)
        }

        let terminateToken = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == self.currentPID else { return }
            let oldPID = app.processIdentifier
            self.detachCurrent()
            self.logger.info("target pid=\(oldPID) terminated; waiting for relaunch")
            if let replacement = findRunningApp(bundleID: self.config.bundleID, name: self.config.appName) {
                self.attach(to: replacement)
            }
        }

        // Pure event-driven Space change hook: caches any newly visible Gemini windows
        // whenever the user switches Mission Control Spaces.
        let spaceToken = nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let appEl = self.currentAppElement else { return }
            for win in axAllDiscoverableWindows(of: appEl) {
                self.registerWindowTree(win)
            }
            self.onSpaceChange?()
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

    private func attach(to app: NSRunningApplication) {
        let pid = app.processIdentifier
        if currentPID == pid, observer != nil { return }
        detachCurrent()

        let appElement = AXUIElementCreateApplication(pid)
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<AXProcessMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleAXCallback(element: element, notification: notification as String)
        }

        var createdObserver: AXObserver?
        let err = AXObserverCreate(pid, callback, &createdObserver)
        guard err == .success, let createdObserver else {
            logger.error("AXObserverCreate failed for pid=\(pid) error=\(err.rawValue)")
            return
        }

        currentPID = pid
        currentAppElement = appElement
        observer = createdObserver

        if config.enhanceAccessibility {
            let enhErr = setEnhancedUserInterface(appElement, true)
            logger.info("set AXEnhancedUserInterface=true on pid=\(pid) -> \(enhErr.rawValue)")
        }

        _ = registerIfNeeded(appElement, notifications: Self.appNotifications)
        let windows = axAllDiscoverableWindows(of: appElement)
        for window in windows {
            registerWindowTree(window)
        }

        let source = AXObserverGetRunLoopSource(createdObserver)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)

        logger.info(
            "attached pid=\(pid) bundle=\(app.bundleIdentifier ?? "?") trackedWindows=\(trackedWindows.count) watchedNodes=\(registeredNodes.count)"
        )
        onAttach?(pid, appElement)
    }

    private func detachCurrent() {
        let oldPID = currentPID
        if let observer {
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        observer = nil
        currentPID = nil
        currentAppElement = nil
        registeredNodes.removeAll()
        trackedWindows.removeAll()
        fallbackContainers.removeAll()
        if let oldPID {
            onDetach?(oldPID)
        }
    }

    @discardableResult
    private func registerIfNeeded(_ element: AXUIElement, notifications: [String]) -> Int {
        guard let observer else { return 0 }
        let ref = AXNodeRef(element)
        guard registeredNodes.insert(ref).inserted else {
            return 0
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var added = 0
        for name in notifications {
            let error = AXObserverAddNotification(observer, element, name as CFString, refcon)
            switch error {
            case .success, .notificationAlreadyRegistered:
                added += 1
            case .notificationUnsupported, .invalidUIElement, .cannotComplete:
                break
            default:
                logger.warn("register \(name) returned AXError \(error.rawValue)")
            }
        }
        return added
    }

    private func handleAXCallback(element: AXUIElement, notification: String) {
        guard let pid = currentPID else { return }

        if notification == (kAXUIElementDestroyedNotification as String) {
            let ref = AXNodeRef(element)
            registeredNodes.remove(ref)
            trackedWindows.remove(ref)
            fallbackContainers.remove(ref)
            return
        }

        // Recover & cache the enclosing AXWindow from ANY incoming event node (works even
        // when the window is on another Space and hidden from `kAXWindowsAttribute`).
        if let win = axEnclosingWindow(of: element) {
            registerWindowTree(win)
        } else {
            let role = axString(element, kAXRoleAttribute as String) ?? ""
            let subrole = axString(element, kAXSubroleAttribute as String) ?? ""
            if subrole == "AXHostingView" || role == "AXWebArea" || role == "AXScrollArea" {
                fallbackContainers.insert(AXNodeRef(element))
                _ = registerIfNeeded(element, notifications: Self.containerNotifications)
            }
        }

        if notification == (kAXWindowCreatedNotification as String)
            || notification == (kAXMainWindowChangedNotification as String)
            || notification == (kAXFocusedWindowChangedNotification as String),
           let appEl = currentAppElement {
            for win in axAllDiscoverableWindows(of: appEl) {
                registerWindowTree(win)
            }
        }

        onNotification(pid, notification, element)
    }
}
