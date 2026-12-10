import AppKit
import ApplicationServices
import Dispatch
import Foundation
import OSLog

public enum OperatingMode: String, Codable, CaseIterable, Sendable {
    case standard
    case strict
    case dryRun

    public var displayName: String {
        switch self {
        case .standard: return "标准模式（高危黑名单拦截）"
        case .strict: return "严格模式（白名单放行 + 黑名单）"
        case .dryRun: return "演练模式（Dry-Run 仅记录不点击）"
        }
    }

    public var shortBadge: String {
        switch self {
        case .standard: return "标准"
        case .strict: return "严格"
        case .dryRun: return "演练"
        }
    }
}

public enum DaemonRunState: Equatable, Sendable {
    case untrusted
    case paused
    case waitingForGemini
    case guarding(pid: pid_t)
}

public struct ActivityEntry: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case allowed
        case blocked
        case dryRun
        case error
    }

    public let timestamp: Date
    public let kind: Kind
    public let fingerprint: String
    public let commandPreview: String
    public let fullCommand: String
    public let reason: String

    public init(
        timestamp: Date = Date(),
        kind: Kind,
        fingerprint: String,
        commandPreview: String,
        fullCommand: String,
        reason: String
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.fingerprint = fingerprint
        self.commandPreview = commandPreview
        self.fullCommand = fullCommand
        self.reason = reason
    }
}

public struct EngineSnapshot: Equatable, Sendable {
    public var runState: DaemonRunState
    public var mode: OperatingMode
    public var isPaused: Bool
    public var showCountInMenuBar: Bool
    public var crossChatEnabled: Bool
    public var returnToOriginChat: Bool
    public var activeCrossChatTarget: String?
    public var allowedCount: Int
    public var blockedCount: Int
    public var dryRunCount: Int
    public var hasUnreadBlockedAlert: Bool
    public var justClickedFlash: Bool
    public var recentEntries: [ActivityEntry]

    public init(
        runState: DaemonRunState = .waitingForGemini,
        mode: OperatingMode = .standard,
        isPaused: Bool = false,
        showCountInMenuBar: Bool = false,
        crossChatEnabled: Bool = true,
        returnToOriginChat: Bool = true,
        activeCrossChatTarget: String? = nil,
        allowedCount: Int = 0,
        blockedCount: Int = 0,
        dryRunCount: Int = 0,
        hasUnreadBlockedAlert: Bool = false,
        justClickedFlash: Bool = false,
        recentEntries: [ActivityEntry] = []
    ) {
        self.runState = runState
        self.mode = mode
        self.isPaused = isPaused
        self.showCountInMenuBar = showCountInMenuBar
        self.crossChatEnabled = crossChatEnabled
        self.returnToOriginChat = returnToOriginChat
        self.activeCrossChatTarget = activeCrossChatTarget
        self.allowedCount = allowedCount
        self.blockedCount = blockedCount
        self.dryRunCount = dryRunCount
        self.hasUnreadBlockedAlert = hasUnreadBlockedAlert
        self.justClickedFlash = justClickedFlash
        self.recentEntries = recentEntries
    }
}

/// Persisted lightweight UI preferences stored in ~/.config/gemini-autoallow/ui-state.json
public struct PersistedUIState: Codable, Sendable {
    public var mode: OperatingMode
    public var isPaused: Bool
    public var showCountInMenuBar: Bool
    public var crossChatEnabled: Bool?
    public var returnToOriginChat: Bool?

    public init(
        mode: OperatingMode = .standard,
        isPaused: Bool = false,
        showCountInMenuBar: Bool = false,
        crossChatEnabled: Bool? = true,
        returnToOriginChat: Bool? = true
    ) {
        self.mode = mode
        self.isPaused = isPaused
        self.showCountInMenuBar = showCountInMenuBar
        self.crossChatEnabled = crossChatEnabled
        self.returnToOriginChat = returnToOriginChat
    }

    public static var fileURL: URL {
        realUserHomeDirectory()
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("gemini-autoallow", isDirectory: true)
            .appendingPathComponent("ui-state.json")
    }

    public static func load() -> PersistedUIState {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedUIState.self, from: data) else {
            return PersistedUIState()
        }
        return decoded
    }

    public func save() {
        let dir = Self.fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }
}

/// Tracks an in-flight switch to a flagged background conversation while waiting for
/// Gemini's slow conversation DOM/SwiftUI hydration (up to ~7 seconds).
private final class PendingCrossChatSwitch {
    let targetTitle: String
    let originTitle: String?
    let startedAt: Date
    var retryItems: [DispatchWorkItem] = []

    init(targetTitle: String, originTitle: String?, startedAt: Date = Date()) {
        self.targetTitle = targetTitle
        self.originTitle = originTitle
        self.startedAt = startedAt
    }

    func cancelRetries() {
        for item in retryItems {
            item.cancel()
        }
        retryItems.removeAll()
    }
}

/// Central event-driven coordinator.
/// - ALL Accessibility IPC, tree scanning, debouncing, and file persistence execute strictly
///   on `workerQueue` (off `@MainActor`), keeping Menu Bar clicks instant (< 0.2ms).
/// - `snapshot` is protected by `stateLock` so UI reads never wait behind AX IPC.
public final class AutoAllowEngine: @unchecked Sendable {
    public struct Config: Sendable {
        public var bundleID: String?
        public var appName: String?
        public var debounceMs: Int
        public var nodeBudget: Int
        public var enhanceAccessibility: Bool
        public var allowWithoutDeny: Bool
        public var maxHistoryCount: Int
        public var persistPreferences: Bool

        public init(
            bundleID: String? = defaultGeminiBundleID,
            appName: String? = defaultGeminiAppName,
            debounceMs: Int = 300,
            nodeBudget: Int = 600,
            enhanceAccessibility: Bool = false,
            allowWithoutDeny: Bool = false,
            maxHistoryCount: Int = 12,
            persistPreferences: Bool = true
        ) {
            self.bundleID = bundleID
            self.appName = appName
            self.debounceMs = debounceMs
            self.nodeBudget = nodeBudget
            self.enhanceAccessibility = enhanceAccessibility
            self.allowWithoutDeny = allowWithoutDeny
            self.maxHistoryCount = maxHistoryCount
            self.persistPreferences = persistPreferences
        }
    }

    private static let slowSwitchProbeOffsets: [TimeInterval] = [0.5, 1.2, 2.2, 3.5, 5.0, 7.0]
    private static let opportunisticSidebarMinInterval: TimeInterval = 2.5

    public let config: Config
    public let syncLog: SyncLogger
    private let osLog = Logger(subsystem: "io.local.gemini-autoallow", category: "engine")

    private let workerQueue = DispatchQueue(label: "io.local.gemini-autoallow.ax-worker", qos: .utility)
    private let debouncer: DebounceScheduler
    private let stateLock = NSLock()
    private var _snapshot: EngineSnapshot

    // Worker-queue confined mutable state
    private let cache = CardDecisionCache()
    private var conversationCooldownUntil: [String: Date] = [:]
    private var lastSidebarScanAt: Date = .distantPast
    private var pendingForceSidebarScan: Bool = false
    private var pendingSwitch: PendingCrossChatSwitch?
    private var returnSwitchWorkItem: DispatchWorkItem?
    private var bannerFollowUpWorkItem: DispatchWorkItem?
    private var flashClearWorkItem: DispatchWorkItem?
    private var basePolicy: GuardrailPolicy
    private var monitor: AXProcessMonitor?
    private var bannerWatcher: NotificationBannerWatcher?
    private var reloadDirFD: Int32 = -1
    private var reloadSource: DispatchSourceFileSystemObject?
    private var reloadInProgress = false

    public var snapshot: EngineSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _snapshot
    }

    public var onStateChange: ((EngineSnapshot) -> Void)?

    public init(
        config: Config = Config(),
        initialMode: OperatingMode? = nil,
        syncLog: SyncLogger = SyncLogger()
    ) {
        self.config = config
        self.syncLog = syncLog
        self.debouncer = DebounceScheduler(delayMilliseconds: config.debounceMs, queue: workerQueue)
        self.basePolicy = GuardrailPolicy.loadDefault()

        let saved = config.persistPreferences ? PersistedUIState.load() : PersistedUIState()
        let effectiveMode = initialMode ?? saved.mode
        self._snapshot = EngineSnapshot(
            runState: .waitingForGemini,
            mode: effectiveMode,
            isPaused: saved.isPaused,
            showCountInMenuBar: saved.showCountInMenuBar,
            crossChatEnabled: saved.crossChatEnabled ?? true,
            returnToOriginChat: saved.returnToOriginChat ?? true
        )
    }

    @discardableResult
    private func mutateSnapshot<T>(_ body: (inout EngineSnapshot) -> T) -> T {
        stateLock.lock()
        let before = _snapshot
        let result = body(&_snapshot)
        let after = _snapshot
        let changed = (after != before)
        stateLock.unlock()

        if changed {
            onStateChange?(after)
        }
        return result
    }

    // MARK: - Lifecycle

    public func start() {
        workerQueue.async { [weak self] in
            guard let self else { return }
            self.startHotReloadWatcherOnWorker()
            _ = self.refreshTrustAndAttachmentOnWorker(promptTrust: false)
        }
    }

    public func stop() {
        workerQueue.async { [weak self] in
            guard let self else { return }
            self.debouncer.cancel()
            self.cancelPendingSwitchOnWorker()
            self.returnSwitchWorkItem?.cancel()
            self.bannerFollowUpWorkItem?.cancel()
            self.flashClearWorkItem?.cancel()
            self.stopHotReloadWatcherOnWorker()
            self.bannerWatcher?.stop()
            self.bannerWatcher = nil
            self.monitor?.stop()
            self.monitor = nil
        }
    }

    // MARK: - Zero-Polling Unsandboxed Self-Sign & Hot-Reload Trigger (kqueue EVFILT_VNODE)

    private func startHotReloadWatcherOnWorker() {
        guard config.persistPreferences, reloadSource == nil else { return }
        let configDir = realUserHomeDirectory()
            .appendingPathComponent(".config/gemini-autoallow", isDirectory: true)
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        let triggerURL = configDir.appendingPathComponent("reload.trigger")
        try? FileManager.default.removeItem(at: triggerURL)

        let fd = Darwin.open(configDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        reloadDirFD = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename],
            queue: workerQueue
        )
        src.setEventHandler { [weak self] in
            self?.checkHotReloadTriggerOnWorker(configDir: configDir)
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        reloadSource = src
        src.resume()
    }

    private func stopHotReloadWatcherOnWorker() {
        reloadSource?.cancel()
        reloadSource = nil
        reloadDirFD = -1
    }

    private func checkHotReloadTriggerOnWorker(configDir: URL) {
        guard !reloadInProgress else { return }
        let triggerURL = configDir.appendingPathComponent("reload.trigger")
        guard FileManager.default.fileExists(atPath: triggerURL.path) else { return }
        try? FileManager.default.removeItem(at: triggerURL)

        let repoFileURL = configDir.appendingPathComponent("repo-path.txt")
        guard let repoPath = (try? String(contentsOf: repoFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !repoPath.isEmpty else {
            syncLog.warn("HOT-RELOAD ignored: missing ~/.config/gemini-autoallow/repo-path.txt")
            return
        }
        let scriptPath = (repoPath as NSString).appendingPathComponent("scripts/install-launchagent.sh")

        var st = stat()
        guard stat(scriptPath, &st) == 0, st.st_uid == getuid() else {
            syncLog.warn("HOT-RELOAD ignored: missing or untrusted script at \(scriptPath)")
            return
        }

        reloadInProgress = true
        syncLog.info("HOT-RELOAD trigger detected; staging & signing updated bundle via \(scriptPath)...")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptPath, "--hot-swap"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
            proc.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if proc.terminationStatus == 0 {
                syncLog.info("HOT-RELOAD bundle updated cleanly; exiting for launchd KeepAlive respawn")
                DispatchQueue.main.async {
                    NSApplication.shared.terminate(nil)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    Darwin.exit(0)
                }
            } else {
                reloadInProgress = false
                syncLog.error("HOT-RELOAD failed (exit \(proc.terminationStatus)): \(truncate(output.replacingOccurrences(of: "\n", with: " "), 200))")
            }
        } catch {
            reloadInProgress = false
            syncLog.error("HOT-RELOAD spawn error: \(error.localizedDescription)")
        }
    }

    /// Non-blocking trust refresh called when the Menu Bar dropdown opens.
    public func refreshTrustInBackground() {
        workerQueue.async { [weak self] in
            _ = self?.refreshTrustAndAttachmentOnWorker(promptTrust: false)
        }
    }

    /// Synchronous variant used by `--once` / `--headless` CLI startup and Grant button.
    @discardableResult
    public func refreshTrustAndAttachment(promptTrust: Bool = false) -> Bool {
        if promptTrust {
            _ = isTrustedAXClient(prompt: true)
        }
        return workerQueue.sync {
            self.refreshTrustAndAttachmentOnWorker(promptTrust: false)
        }
    }

    private func refreshTrustAndAttachmentOnWorker(promptTrust: Bool) -> Bool {
        let trusted = isTrustedAXClient(prompt: promptTrust)
        guard trusted else {
            debouncer.cancel()
            cancelPendingSwitchOnWorker()
            bannerWatcher?.stop()
            bannerWatcher = nil
            monitor?.stop()
            monitor = nil
            mutateSnapshot { $0.runState = .untrusted }
            return false
        }

        if monitor == nil {
            startMonitorOnWorker()
        }
        if bannerWatcher == nil {
            startBannerWatcherOnWorker()
        }
        recomputeRunStateOnWorker()
        return true
    }

    // MARK: - Instant Menu Controls (0ms RAM update + async worker execution)

    public func setPaused(_ paused: Bool) {
        mutateSnapshot {
            $0.isPaused = paused
            if paused {
                $0.activeCrossChatTarget = nil
                if $0.runState != .untrusted {
                    $0.runState = .paused
                }
            }
        }
        syncLog.info("auto-allow \(paused ? "paused" : "resumed")")
        workerQueue.async { [weak self] in
            guard let self else { return }
            if paused {
                self.debouncer.cancel()
                self.cancelPendingSwitchOnWorker()
            }
            self.recomputeRunStateOnWorker()
            self.persistUIStateOnWorker()
            if !paused {
                _ = self.scanNowOnWorker(forceSidebar: true)
            }
        }
    }

    public func togglePaused() {
        setPaused(!snapshot.isPaused)
    }

    public func setMode(_ mode: OperatingMode) {
        let paused = mutateSnapshot { snap -> Bool in
            snap.mode = mode
            return snap.isPaused
        }
        syncLog.info("operating mode switched to \(mode.rawValue)")
        workerQueue.async { [weak self] in
            guard let self else { return }
            self.cache.clearAll()
            self.conversationCooldownUntil.removeAll()
            self.basePolicy = GuardrailPolicy.loadDefault()
            self.persistUIStateOnWorker()
            if !paused {
                _ = self.scanNowOnWorker(forceSidebar: true)
            }
        }
    }

    public func setShowCountInMenuBar(_ show: Bool) {
        mutateSnapshot { $0.showCountInMenuBar = show }
        workerQueue.async { [weak self] in
            self?.persistUIStateOnWorker()
        }
    }

    public func setCrossChatEnabled(_ enabled: Bool) {
        let paused = mutateSnapshot { snap -> Bool in
            snap.crossChatEnabled = enabled
            if !enabled {
                snap.activeCrossChatTarget = nil
            }
            return snap.isPaused
        }
        syncLog.info("cross-conversation auto-switch \(enabled ? "enabled" : "disabled")")
        workerQueue.async { [weak self] in
            guard let self else { return }
            if !enabled {
                self.cancelPendingSwitchOnWorker()
            }
            self.persistUIStateOnWorker()
            if enabled && !paused {
                _ = self.scanNowOnWorker(forceSidebar: true)
            }
        }
    }

    public func setReturnToOriginChat(_ enabled: Bool) {
        mutateSnapshot { $0.returnToOriginChat = enabled }
        workerQueue.async { [weak self] in
            self?.persistUIStateOnWorker()
        }
    }

    public func acknowledgeAlerts() {
        mutateSnapshot {
            if $0.hasUnreadBlockedAlert {
                $0.hasUnreadBlockedAlert = false
            }
        }
    }

    public func clearHistoryAndCache() {
        mutateSnapshot {
            $0.recentEntries.removeAll()
            $0.hasUnreadBlockedAlert = false
            $0.activeCrossChatTarget = nil
        }
        syncLog.info("cleared history, card cache, and cross-chat cooldowns")
        workerQueue.async { [weak self] in
            guard let self else { return }
            self.cache.clearAll()
            self.conversationCooldownUntil.removeAll()
            self.cancelPendingSwitchOnWorker()
        }
    }

    public func scanNowInBackground() {
        workerQueue.async { [weak self] in
            _ = self?.scanNowOnWorker(forceSidebar: true)
        }
    }

    /// Synchronous scan entry point for `--once` CLI mode.
    @discardableResult
    public func scanNow() -> Int {
        workerQueue.sync {
            self.scanNowOnWorker(forceSidebar: true)
        }
    }

    private func scanNowOnWorker(forceSidebar: Bool) -> Int {
        guard isTrustedAXClient(prompt: false) else {
            mutateSnapshot { $0.runState = .untrusted }
            return 0
        }
        if let monitor, monitor.attachedAppElement != nil {
            return inspectRootsOnWorker(
                monitor.activeAndOffSpaceScanRoots(refreshWindows: true),
                forceSidebarScan: forceSidebar
            )
        }
        if let app = findRunningApp(bundleID: config.bundleID, name: config.appName) {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.75)
            return inspectRootsOnWorker(
                axAllDiscoverableWindows(of: appEl),
                forceSidebarScan: forceSidebar
            )
        }
        return 0
    }

    // MARK: - Worker-Queue AX Observation & Scanning

    private func startBannerWatcherOnWorker() {
        let watcher = NotificationBannerWatcher(
            logger: syncLog,
            workQueue: workerQueue
        ) { [weak self] _ in
            guard let self, !self.snapshot.isPaused else { return }
            self.pendingForceSidebarScan = true
            self.scheduleDebouncedScanOnWorker()

            self.bannerFollowUpWorkItem?.cancel()
            let followUp = DispatchWorkItem { [weak self] in
                guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
                _ = self.inspectRootsOnWorker(
                    monitor.activeAndOffSpaceScanRoots(),
                    forceSidebarScan: true
                )
            }
            self.bannerFollowUpWorkItem = followUp
            self.workerQueue.asyncAfter(deadline: .now() + 0.7, execute: followUp)
        }
        self.bannerWatcher = watcher
        watcher.start()
    }

    private func startMonitorOnWorker() {
        let procMonitor = AXProcessMonitor(
            config: .init(
                bundleID: config.bundleID,
                appName: config.appName,
                enhanceAccessibility: config.enhanceAccessibility
            ),
            logger: syncLog,
            workQueue: workerQueue,
            onAttach: { [weak self] _, _ in
                guard let self else { return }
                self.recomputeRunStateOnWorker()
                if !self.snapshot.isPaused {
                    self.pendingForceSidebarScan = true
                    self.scheduleDebouncedScanOnWorker()
                }
            },
            onDetach: { [weak self] _ in
                guard let self else { return }
                self.debouncer.cancel()
                self.cancelPendingSwitchOnWorker()
                self.cache.clearAll()
                self.conversationCooldownUntil.removeAll()
                self.recomputeRunStateOnWorker()
            },
            onSpaceChange: { [weak self] in
                guard let self, !self.snapshot.isPaused else { return }
                self.pendingForceSidebarScan = true
                self.scheduleDebouncedScanOnWorker()
            },
            onNotification: { [weak self] _, notification, _ in
                guard let self, !self.snapshot.isPaused else { return }
                if notification == (kAXLayoutChangedNotification as String)
                    || notification == (kAXWindowCreatedNotification as String)
                    || notification == (kAXFocusedWindowChangedNotification as String)
                    || notification == (kAXMainWindowChangedNotification as String) {
                    self.scheduleDebouncedScanOnWorker()
                }
            }
        )
        self.monitor = procMonitor
        procMonitor.start()
    }

    private func scheduleDebouncedScanOnWorker() {
        debouncer.schedule { [weak self] in
            guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
            let forceSidebar = self.pendingForceSidebarScan
            self.pendingForceSidebarScan = false
            _ = self.inspectRootsOnWorker(
                monitor.activeAndOffSpaceScanRoots(),
                forceSidebarScan: forceSidebar
            )
        }
    }

    @discardableResult
    private func inspectRootsOnWorker(_ roots: [AXUIElement], forceSidebarScan: Bool) -> Int {
        guard !roots.isEmpty else { return 0 }

        let currentSnap = snapshot
        var effectivePolicy = basePolicy
        effectivePolicy.mode = (currentSnap.mode == .strict) ? .strictAllowlist : .standard
        let guardrail = CommandGuardrail(policy: effectivePolicy)
        let reader = LiveAXTreeReader()
        let scanner = CardScanner(
            reader: reader,
            config: ScanConfig(
                nodeBudget: config.nodeBudget,
                requirePairedDenyButton: !config.allowWithoutDeny
            )
        )

        var handled = 0
        var blockedInCurrentPass = false

        // Priority 1: Tail-first scan of active conversation(s) for Run Command cards
        for root in roots {
            guard let card = scanner.scanWindow(AXNodeRef(root)) else { continue }
            if cache.shouldSkip(fingerprint: card.fingerprint) != nil {
                continue
            }

            let verdict = guardrail.evaluate(cardTexts: card.extractedTexts)
            let singleLine = card.commandText
                .replacingOccurrences(of: "\n", with: " ⏎ ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let crossPrefix = pendingSwitch.map { "[跨会话: \(truncate($0.targetTitle, 20))] " } ?? ""
            let preview = truncate(crossPrefix + (singleLine.isEmpty ? "(空内容卡片)" : singleLine), 76)

            switch verdict {
            case .block(let reason):
                blockedInCurrentPass = true
                cache.recordBlocked(fingerprint: card.fingerprint)
                if let activeSwitch = pendingSwitch {
                    setConversationCooldownOnWorker(activeSwitch.targetTitle, seconds: 600)
                    cancelPendingSwitchOnWorker()
                }
                let entry = ActivityEntry(
                    kind: .blocked,
                    fingerprint: card.fingerprint,
                    commandPreview: preview,
                    fullCommand: card.commandText,
                    reason: reason
                )
                mutateSnapshot {
                    $0.blockedCount += 1
                    $0.hasUnreadBlockedAlert = true
                    self.insertEntryIntoSnapshot(&$0, entry)
                }
                let msg = "BLOCKED fp=\(card.fingerprint) reason=\(q(reason)) cmd=\(q(preview))"
                syncLog.warn(msg)
                osLog.warning("\(msg, privacy: .public)")

            case .allow(let reason):
                if currentSnap.mode == .dryRun {
                    cache.recordBlocked(fingerprint: card.fingerprint)
                    if let activeSwitch = pendingSwitch {
                        setConversationCooldownOnWorker(activeSwitch.targetTitle, seconds: 60)
                        let originToRestore = activeSwitch.originTitle
                        let targetDone = activeSwitch.targetTitle
                        cancelPendingSwitchOnWorker()
                        maybeReturnToOriginOnWorker(originTitle: originToRestore, fromTarget: targetDone)
                    }
                    let entry = ActivityEntry(
                        kind: .dryRun,
                        fingerprint: card.fingerprint,
                        commandPreview: preview,
                        fullCommand: card.commandText,
                        reason: reason
                    )
                    mutateSnapshot {
                        $0.dryRunCount += 1
                        self.insertEntryIntoSnapshot(&$0, entry)
                    }
                    let msg = "DRY-RUN ALLOW fp=\(card.fingerprint) btn=\(q(card.buttonLabel)) visited=\(card.visitedNodes) cmd=\(q(preview))"
                    syncLog.info(msg)
                    osLog.info("\(msg, privacy: .public)")
                    handled += 1
                } else {
                    let pressErr = axPerformPress(card.allowButton.element)
                    if pressErr == .success {
                        cache.recordClicked(fingerprint: card.fingerprint)
                        let entry = ActivityEntry(
                            kind: .allowed,
                            fingerprint: card.fingerprint,
                            commandPreview: preview,
                            fullCommand: card.commandText,
                            reason: reason
                        )
                        mutateSnapshot {
                            $0.allowedCount += 1
                            $0.hasUnreadBlockedAlert = false
                            $0.justClickedFlash = true
                            self.insertEntryIntoSnapshot(&$0, entry)
                        }
                        scheduleFlashClearOnWorker()
                        let msg = "ALLOWED fp=\(card.fingerprint) btn=\(q(card.buttonLabel)) visited=\(card.visitedNodes) cmd=\(q(preview))"
                        syncLog.info(msg)
                        osLog.info("\(msg, privacy: .public)")
                        handled += 1

                        if let activeSwitch = pendingSwitch {
                            setConversationCooldownOnWorker(activeSwitch.targetTitle, seconds: 6)
                            let originToRestore = activeSwitch.originTitle
                            let targetDone = activeSwitch.targetTitle
                            cancelPendingSwitchOnWorker()
                            maybeReturnToOriginOnWorker(originTitle: originToRestore, fromTarget: targetDone)
                        }
                    } else {
                        let entry = ActivityEntry(
                            kind: .error,
                            fingerprint: card.fingerprint,
                            commandPreview: preview,
                            fullCommand: card.commandText,
                            reason: "AXPress error \(pressErr.rawValue)"
                        )
                        mutateSnapshot {
                            self.insertEntryIntoSnapshot(&$0, entry)
                        }
                        let msg = "AXPress failed (\(pressErr.rawValue)) fp=\(card.fingerprint)"
                        syncLog.error(msg)
                        osLog.error("\(msg, privacy: .public)")
                    }
                }
            }
        }

        // Priority 2: Scan SwiftUI sidebar for orange-flagged background chats when idle.
        // Throttled during rapid foreground token streaming unless woken by banner / attach / manual scan.
        let now = Date()
        let sidebarDue = forceSidebarScan || (now.timeIntervalSince(lastSidebarScanAt) >= Self.opportunisticSidebarMinInterval)
        if handled == 0 && !blockedInCurrentPass && currentSnap.crossChatEnabled && pendingSwitch == nil && sidebarDue {
            lastSidebarScanAt = now
            attemptCrossConversationSwitchOnWorker(roots: roots, reader: reader, now: now, logSummary: forceSidebarScan)
        }

        return handled
    }

    // MARK: - Cross-Conversation Slow-Switch Coordinator (Worker Queue)

    private func attemptCrossConversationSwitchOnWorker(
        roots: [AXUIElement],
        reader: LiveAXTreeReader,
        now: Date,
        logSummary: Bool = false
    ) {
        let sidebarScanner = SidebarScanner(reader: reader)
        pruneConversationCooldownsOnWorker(now: now)

        for root in roots {
            let scan = sidebarScanner.scanSidebar(in: AXNodeRef(root))
            if logSummary {
                let flaggedNames = scan.flaggedBackgroundConversations.map(\.cleanTitle).joined(separator: ", ")
                syncLog.info("sidebar summary: rows=\(scan.allConversations.count) selected=\(q(scan.selectedConversation?.cleanTitle ?? "none")) flagged=[\(flaggedNames)]")
            }
            guard let targetItem = scan.flaggedBackgroundConversations.first(where: { item in
                !isConversationInCooldownOnWorker(item.cleanTitle, now: now)
            }) else {
                continue
            }

            let originTitle: String? = {
                if let sel = scan.selectedConversation?.cleanTitle, !sel.isEmpty {
                    return sel
                }
                if !scan.windowChatTitle.isEmpty {
                    return scan.windowChatTitle
                }
                return nil
            }()

            setConversationCooldownOnWorker(targetItem.cleanTitle, seconds: 12, now: now)

            let activation = axActivateSidebarRow(targetItem.pressTarget.element)
            guard activation.ok else {
                syncLog.warn(
                    "cross-chat sidebar activation failed (\(activation.detail)) for \(q(targetItem.cleanTitle))"
                )
                continue
            }

            let session = PendingCrossChatSwitch(
                targetTitle: targetItem.cleanTitle,
                originTitle: originTitle,
                startedAt: now
            )
            pendingSwitch = session
            mutateSnapshot { $0.activeCrossChatTarget = targetItem.cleanTitle }

            syncLog.info(
                "CROSS-CHAT switching via \(activation.detail) to \(q(targetItem.cleanTitle)) (origin=\(q(originTitle ?? "none")))"
            )

            let offsets = Self.slowSwitchProbeOffsets
            for (idx, delay) in offsets.enumerated() {
                let isLastProbe = (idx == offsets.count - 1)
                let work = DispatchWorkItem { [weak self, weak session] in
                    guard let self,
                          !self.snapshot.isPaused,
                          let session,
                          self.pendingSwitch === session,
                          let monitor = self.monitor else { return }

                    let roots = monitor.activeAndOffSpaceScanRoots()
                    let acted = self.inspectRootsOnWorker(roots, forceSidebarScan: false)

                    if isLastProbe, acted == 0, self.pendingSwitch === session {
                        self.syncLog.info(
                            "CROSS-CHAT timeout (7.0s) without Run Command card in \(q(session.targetTitle)); cooling down 180s"
                        )
                        self.setConversationCooldownOnWorker(session.targetTitle, seconds: 180)
                        let originToRestore = session.originTitle
                        let timedOutTarget = session.targetTitle
                        self.cancelPendingSwitchOnWorker()
                        self.maybeReturnToOriginOnWorker(
                            originTitle: originToRestore,
                            fromTarget: timedOutTarget
                        )
                    }
                }
                session.retryItems.append(work)
                workerQueue.asyncAfter(deadline: .now() + delay, execute: work)
            }
            break
        }
    }

    private func maybeReturnToOriginOnWorker(originTitle: String?, fromTarget: String) {
        guard snapshot.returnToOriginChat,
              let originTitle,
              !originTitle.isEmpty,
              !ConversationTitleMatcher.titlesMatch(originTitle, fromTarget) else {
            return
        }

        returnSwitchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
            let sidebarScanner = SidebarScanner(reader: LiveAXTreeReader())
            for root in monitor.activeAndOffSpaceScanRoots() {
                if let originRow = sidebarScanner.findConversationRow(
                    matchingTitle: originTitle,
                    in: AXNodeRef(root)
                ), !originRow.isSelected {
                    let restore = axActivateSidebarRow(originRow.pressTarget.element)
                    if restore.ok {
                        self.syncLog.info("CROSS-CHAT restored origin conversation \(q(originTitle)) via \(restore.detail)")
                    }
                    break
                }
            }
        }
        returnSwitchWorkItem = item
        workerQueue.asyncAfter(deadline: .now() + 0.45, execute: item)
    }

    private func cancelPendingSwitchOnWorker() {
        pendingSwitch?.cancelRetries()
        pendingSwitch = nil
        mutateSnapshot { $0.activeCrossChatTarget = nil }
    }

    private func conversationKey(_ title: String) -> String {
        ConversationTitleMatcher.stripTrailingEllipsis(title).lowercased()
    }

    private func setConversationCooldownOnWorker(_ title: String, seconds: TimeInterval, now: Date = Date()) {
        conversationCooldownUntil[conversationKey(title)] = now.addingTimeInterval(seconds)
    }

    private func isConversationInCooldownOnWorker(_ title: String, now: Date = Date()) -> Bool {
        let key = conversationKey(title)
        for (storedKey, until) in conversationCooldownUntil where until > now {
            if storedKey == key || ConversationTitleMatcher.titlesMatch(storedKey, key) {
                return true
            }
        }
        return false
    }

    private func pruneConversationCooldownsOnWorker(now: Date) {
        conversationCooldownUntil = conversationCooldownUntil.filter { $0.value > now }
    }

    // MARK: - Testing & Helpers

    public func recordSyntheticEventForTesting(_ entry: ActivityEntry) {
        mutateSnapshot {
            switch entry.kind {
            case .allowed:
                $0.allowedCount += 1
                $0.hasUnreadBlockedAlert = false
            case .blocked:
                $0.blockedCount += 1
                $0.hasUnreadBlockedAlert = true
            case .dryRun:
                $0.dryRunCount += 1
            case .error:
                break
            }
            insertEntryIntoSnapshot(&$0, entry)
        }
    }

    private func insertEntryIntoSnapshot(_ snap: inout EngineSnapshot, _ entry: ActivityEntry) {
        snap.recentEntries.insert(entry, at: 0)
        if snap.recentEntries.count > config.maxHistoryCount {
            snap.recentEntries.removeLast(snap.recentEntries.count - config.maxHistoryCount)
        }
    }

    private func scheduleFlashClearOnWorker() {
        flashClearWorkItem?.cancel()
        let clearItem = DispatchWorkItem { [weak self] in
            self?.mutateSnapshot { $0.justClickedFlash = false }
        }
        flashClearWorkItem = clearItem
        workerQueue.asyncAfter(deadline: .now() + 1.5, execute: clearItem)
    }

    private func recomputeRunStateOnWorker() {
        let trusted = isTrustedAXClient(prompt: false)
        let pid = monitor?.attachedPID
        mutateSnapshot {
            if !trusted {
                $0.runState = .untrusted
            } else if $0.isPaused {
                $0.runState = .paused
            } else if let pid {
                $0.runState = .guarding(pid: pid)
            } else {
                $0.runState = .waitingForGemini
            }
        }
    }

    private func persistUIStateOnWorker() {
        guard config.persistPreferences else { return }
        let snap = snapshot
        let state = PersistedUIState(
            mode: snap.mode,
            isPaused: snap.isPaused,
            showCountInMenuBar: snap.showCountInMenuBar,
            crossChatEnabled: snap.crossChatEnabled,
            returnToOriginChat: snap.returnToOriginChat
        )
        state.save()
    }
}
