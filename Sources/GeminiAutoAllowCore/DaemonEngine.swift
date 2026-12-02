import AppKit
import ApplicationServices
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

    public init(
        mode: OperatingMode = .standard,
        isPaused: Bool = false,
        showCountInMenuBar: Bool = false
    ) {
        self.mode = mode
        self.isPaused = isPaused
        self.showCountInMenuBar = showCountInMenuBar
    }

    public static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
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

/// Central event-driven coordinator driving AXProcessMonitor, CardScanner, CommandGuardrail,
/// and publishing zero-polling state updates to the Menu Bar UI (or headless runner).
public final class AutoAllowEngine {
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

    public let config: Config
    public let syncLog: SyncLogger
    private let osLog = Logger(subsystem: "io.local.gemini-autoallow", category: "engine")

    private let debouncer: DebounceScheduler
    private let cache = CardDecisionCache()
    private var basePolicy: GuardrailPolicy
    private var monitor: AXProcessMonitor?
    private var flashClearWorkItem: DispatchWorkItem?

    public private(set) var snapshot: EngineSnapshot {
        didSet {
            if snapshot != oldValue {
                onStateChange?(snapshot)
            }
        }
    }

    public var onStateChange: ((EngineSnapshot) -> Void)?

    public init(
        config: Config = Config(),
        initialMode: OperatingMode? = nil,
        syncLog: SyncLogger = SyncLogger()
    ) {
        self.config = config
        self.syncLog = syncLog
        self.debouncer = DebounceScheduler(delayMilliseconds: config.debounceMs)
        self.basePolicy = GuardrailPolicy.loadDefault()

        let saved = config.persistPreferences ? PersistedUIState.load() : PersistedUIState()
        let effectiveMode = initialMode ?? saved.mode
        self.snapshot = EngineSnapshot(
            runState: .waitingForGemini,
            mode: effectiveMode,
            isPaused: saved.isPaused,
            showCountInMenuBar: saved.showCountInMenuBar
        )
    }

    // MARK: - Lifecycle

    public func start() {
        refreshTrustAndAttachment(promptTrust: false)
    }

    public func stop() {
        debouncer.cancel()
        flashClearWorkItem?.cancel()
        monitor?.stop()
        monitor = nil
    }

    /// Re-checks Accessibility permission on demand (e.g., when user opens menu bar or clicks retry).
    @discardableResult
    public func refreshTrustAndAttachment(promptTrust: Bool = false) -> Bool {
        let trusted = isTrustedAXClient(prompt: promptTrust)
        guard trusted else {
            debouncer.cancel()
            monitor?.stop()
            monitor = nil
            snapshot.runState = .untrusted
            return false
        }

        if monitor == nil {
            startMonitor()
        }
        recomputeRunState()
        return true
    }

    // MARK: - User Controls (from Menu Bar)

    public func setPaused(_ paused: Bool) {
        snapshot.isPaused = paused
        if paused {
            debouncer.cancel()
        }
        recomputeRunState()
        persistUIState()
        syncLog.info("auto-allow \(paused ? "paused" : "resumed")")
        if !paused {
            scanNow()
        }
    }

    public func togglePaused() {
        setPaused(!snapshot.isPaused)
    }

    public func setMode(_ mode: OperatingMode) {
        snapshot.mode = mode
        cache.clearAll()
        basePolicy = GuardrailPolicy.loadDefault()
        persistUIState()
        syncLog.info("operating mode switched to \(mode.rawValue)")
        if !snapshot.isPaused {
            scanNow()
        }
    }

    public func setShowCountInMenuBar(_ show: Bool) {
        snapshot.showCountInMenuBar = show
        persistUIState()
    }

    public func acknowledgeAlerts() {
        if snapshot.hasUnreadBlockedAlert {
            snapshot.hasUnreadBlockedAlert = false
        }
    }

    public func clearHistoryAndCache() {
        cache.clearAll()
        snapshot.recentEntries.removeAll()
        snapshot.hasUnreadBlockedAlert = false
        syncLog.info("cleared history and card decision cache")
    }

    @discardableResult
    public func scanNow() -> Int {
        guard isTrustedAXClient(prompt: false) else {
            snapshot.runState = .untrusted
            return 0
        }
        let appElement: AXUIElement?
        if let attached = monitor?.attachedAppElement {
            appElement = attached
        } else if let app = findRunningApp(bundleID: config.bundleID, name: config.appName) {
            appElement = AXUIElementCreateApplication(app.processIdentifier)
        } else {
            appElement = nil
        }
        guard let appElement else { return 0 }
        return inspectAndAct(appElement: appElement)
    }

    // MARK: - Internal AX Observation & Scanning

    private func startMonitor() {
        let procMonitor = AXProcessMonitor(
            config: .init(
                bundleID: config.bundleID,
                appName: config.appName,
                enhanceAccessibility: config.enhanceAccessibility
            ),
            logger: syncLog,
            onAttach: { [weak self] _, appElement in
                guard let self else { return }
                self.recomputeRunState()
                if !self.snapshot.isPaused {
                    self.debouncer.schedule { [weak self] in
                        self?.inspectAndAct(appElement: appElement)
                    }
                }
            },
            onDetach: { [weak self] _ in
                guard let self else { return }
                self.debouncer.cancel()
                self.cache.clearAll()
                self.recomputeRunState()
            },
            onNotification: { [weak self] _, notification, element in
                guard let self, !self.snapshot.isPaused else { return }

                if notification == (kAXFocusedUIElementChangedNotification as String) {
                    if let label = nodeLabel(element), ButtonKind.isAllowLabel(label) {
                        self.scheduleDebouncedScan()
                    }
                    return
                }

                if notification == (kAXLayoutChangedNotification as String)
                    || notification == (kAXWindowCreatedNotification as String)
                    || notification == (kAXFocusedWindowChangedNotification as String)
                    || notification == (kAXMainWindowChangedNotification as String) {
                    self.scheduleDebouncedScan()
                }
            }
        )
        self.monitor = procMonitor
        procMonitor.start()
    }

    private func scheduleDebouncedScan() {
        debouncer.schedule { [weak self] in
            guard let self, !self.snapshot.isPaused,
                  let appEl = self.monitor?.attachedAppElement else { return }
            self.inspectAndAct(appElement: appEl)
        }
    }

    @discardableResult
    private func inspectAndAct(appElement: AXUIElement) -> Int {
        var effectivePolicy = basePolicy
        effectivePolicy.mode = (snapshot.mode == .strict) ? .strictAllowlist : .standard
        let guardrail = CommandGuardrail(policy: effectivePolicy)
        let scanner = CardScanner(
            reader: LiveAXTreeReader(),
            config: ScanConfig(
                nodeBudget: config.nodeBudget,
                requirePairedDenyButton: !config.allowWithoutDeny
            )
        )

        var handled = 0
        for window in axWindows(appElement) {
            guard let card = scanner.scanWindow(AXNodeRef(window)) else { continue }
            if cache.shouldSkip(fingerprint: card.fingerprint) != nil {
                continue
            }

            let verdict = guardrail.evaluate(cardTexts: card.extractedTexts)
            let singleLine = card.commandText
                .replacingOccurrences(of: "\n", with: " ⏎ ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = truncate(singleLine.isEmpty ? "(空内容卡片)" : singleLine, 72)

            switch verdict {
            case .block(let reason):
                cache.recordBlocked(fingerprint: card.fingerprint)
                snapshot.blockedCount += 1
                snapshot.hasUnreadBlockedAlert = true
                appendEntry(
                    ActivityEntry(
                        kind: .blocked,
                        fingerprint: card.fingerprint,
                        commandPreview: preview,
                        fullCommand: card.commandText,
                        reason: reason
                    )
                )
                let msg = "BLOCKED fp=\(card.fingerprint) reason=\(q(reason)) cmd=\(q(preview))"
                syncLog.warn(msg)
                osLog.warning("\(msg, privacy: .public)")

            case .allow(let reason):
                if snapshot.mode == .dryRun {
                    cache.recordBlocked(fingerprint: card.fingerprint)
                    snapshot.dryRunCount += 1
                    appendEntry(
                        ActivityEntry(
                            kind: .dryRun,
                            fingerprint: card.fingerprint,
                            commandPreview: preview,
                            fullCommand: card.commandText,
                            reason: reason
                        )
                    )
                    let msg = "DRY-RUN ALLOW fp=\(card.fingerprint) visited=\(card.visitedNodes) cmd=\(q(preview))"
                    syncLog.info(msg)
                    osLog.info("\(msg, privacy: .public)")
                    handled += 1
                } else {
                    let pressErr = axPerformPress(card.allowButton.element)
                    if pressErr == .success {
                        cache.recordClicked(fingerprint: card.fingerprint)
                        snapshot.allowedCount += 1
                        snapshot.hasUnreadBlockedAlert = false
                        triggerAllowedFlash()
                        appendEntry(
                            ActivityEntry(
                                kind: .allowed,
                                fingerprint: card.fingerprint,
                                commandPreview: preview,
                                fullCommand: card.commandText,
                                reason: reason
                            )
                        )
                        let msg = "ALLOWED fp=\(card.fingerprint) visited=\(card.visitedNodes) cmd=\(q(preview))"
                        syncLog.info(msg)
                        osLog.info("\(msg, privacy: .public)")
                        handled += 1
                    } else {
                        appendEntry(
                            ActivityEntry(
                                kind: .error,
                                fingerprint: card.fingerprint,
                                commandPreview: preview,
                                fullCommand: card.commandText,
                                reason: "AXPress error \(pressErr.rawValue)"
                            )
                        )
                        let msg = "AXPress failed (\(pressErr.rawValue)) fp=\(card.fingerprint)"
                        syncLog.error(msg)
                        osLog.error("\(msg, privacy: .public)")
                    }
                }
            }
        }
        return handled
    }

    public func recordSyntheticEventForTesting(_ entry: ActivityEntry) {
        switch entry.kind {
        case .allowed:
            snapshot.allowedCount += 1
            snapshot.hasUnreadBlockedAlert = false
        case .blocked:
            snapshot.blockedCount += 1
            snapshot.hasUnreadBlockedAlert = true
        case .dryRun:
            snapshot.dryRunCount += 1
        case .error:
            break
        }
        appendEntry(entry)
    }

    private func appendEntry(_ entry: ActivityEntry) {
        var list = snapshot.recentEntries
        list.insert(entry, at: 0)
        if list.count > config.maxHistoryCount {
            list.removeLast(list.count - config.maxHistoryCount)
        }
        snapshot.recentEntries = list
    }

    private func triggerAllowedFlash() {
        flashClearWorkItem?.cancel()
        snapshot.justClickedFlash = true
        let clearItem = DispatchWorkItem { [weak self] in
            self?.snapshot.justClickedFlash = false
        }
        flashClearWorkItem = clearItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: clearItem)
    }

    private func recomputeRunState() {
        guard isTrustedAXClient(prompt: false) else {
            snapshot.runState = .untrusted
            return
        }
        if snapshot.isPaused {
            snapshot.runState = .paused
            return
        }
        if let pid = monitor?.attachedPID {
            snapshot.runState = .guarding(pid: pid)
        } else {
            snapshot.runState = .waitingForGemini
        }
    }

    private func persistUIState() {
        guard config.persistPreferences else { return }
        let state = PersistedUIState(
            mode: snapshot.mode,
            isPaused: snapshot.isPaused,
            showCountInMenuBar: snapshot.showCountInMenuBar
        )
        state.save()
    }
}
