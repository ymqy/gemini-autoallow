import AppKit
import ApplicationServices
import Foundation

/// Zero-polling AXObserver + NSWorkspace process lifecycle manager.
/// - Attaches automatically when the target app launches or restarts (new PID).
/// - Hooks newly created windows on demand via `kAXWindowCreatedNotification`.
/// - Deduplicates watched AXUIElements via `Set<AXNodeRef>` and cleans up on `kAXUIElementDestroyedNotification`.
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
    private let onNotification: (pid_t, String, AXUIElement) -> Void

    private var currentPID: pid_t?
    private var currentAppElement: AXUIElement?
    private var observer: AXObserver?
    private var registeredNodes = Set<AXNodeRef>()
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
        onNotification: @escaping (pid_t, String, AXUIElement) -> Void
    ) {
        self.config = config
        self.logger = logger
        self.onAttach = onAttach
        self.onDetach = onDetach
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

    public func registerWindowTree(_ window: AXUIElement) {
        guard observer != nil else { return }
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
                    // Watch structural layout hosts (AXHostingView, AXWebArea, AXScrollArea, AXSplitGroup, AXGroup)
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
            // Check if another instance is already running
            if let replacement = findRunningApp(bundleID: self.config.bundleID, name: self.config.appName) {
                self.attach(to: replacement)
            }
        }

        workspaceTokens = [launchToken, terminateToken]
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
        let windows = axWindows(appElement)
        for window in windows {
            registerWindowTree(window)
        }

        let source = AXObserverGetRunLoopSource(createdObserver)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)

        logger.info(
            "attached pid=\(pid) bundle=\(app.bundleIdentifier ?? "?") windows=\(windows.count) watchedNodes=\(registeredNodes.count)"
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
                // Benign for ephemeral/non-supporting AX nodes; never spam logs.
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
            registeredNodes.remove(AXNodeRef(element))
            return
        }

        if notification == (kAXWindowCreatedNotification as String)
            || notification == (kAXMainWindowChangedNotification as String)
            || notification == (kAXFocusedWindowChangedNotification as String) {
            let role = axString(element, kAXRoleAttribute as String)
            if role == (kAXWindowRole as String) {
                registerWindowTree(element)
            } else if let appEl = currentAppElement {
                for win in axWindows(appEl) {
                    registerWindowTree(win)
                }
            }
        }

        onNotification(pid, notification, element)
    }
}
