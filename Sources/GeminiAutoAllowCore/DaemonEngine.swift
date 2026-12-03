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

/// Central event-driven coordinator driving AXProcessMonitor, NotificationBannerWatcher,
/// CardScanner, SidebarScanner, CommandGuardrail, and slow-switch backoff state machine.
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

    // Progressive one-shot probe offsets (seconds) after clicking a flagged sidebar conversation.
    // Handles both fast 0.4s cached switches and slow 5~7s large conversation loads with 0 steady-state timers.
    private static let slowSwitchProbeOffsets: [TimeInterval] = [0.5, 1.2, 2.2, 3.5, 5.0, 7.0]

    public let config: Config
    public let syncLog: SyncLogger
    private let osLog = Logger(subsystem: "io.local.gemini-autoallow", category: "engine")

    private let debouncer: DebounceScheduler
    private let cache = CardDecisionCache()
    private var conversationCooldownUntil: [String: Date] = [:]
    private var pendingSwitch: PendingCrossChatSwitch?
    private var returnSwitchWorkItem: DispatchWorkItem?
    private var bannerFollowUpWorkItem: DispatchWorkItem?
    private var basePolicy: GuardrailPolicy
    private var monitor: AXProcessMonitor?
    private var bannerWatcher: NotificationBannerWatcher?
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
            showCountInMenuBar: saved.showCountInMenuBar,
            crossChatEnabled: saved.crossChatEnabled ?? true,
            returnToOriginChat: saved.returnToOriginChat ?? true
        )
    }

    // MARK: - Lifecycle

    public func start() {
        refreshTrustAndAttachment(promptTrust: false)
    }

    public func stop() {
        debouncer.cancel()
        cancelPendingSwitch()
        returnSwitchWorkItem?.cancel()
        bannerFollowUpWorkItem?.cancel()
        flashClearWorkItem?.cancel()
        bannerWatcher?.stop()
        bannerWatcher = nil
        monitor?.stop()
        monitor = nil
    }

    @discardableResult
    public func refreshTrustAndAttachment(promptTrust: Bool = false) -> Bool {
        let trusted = isTrustedAXClient(prompt: promptTrust)
        guard trusted else {
            debouncer.cancel()
            cancelPendingSwitch()
            bannerWatcher?.stop()
            bannerWatcher = nil
            monitor?.stop()
            monitor = nil
            snapshot.runState = .untrusted
            return false
        }

        if monitor == nil {
            startMonitor()
        }
        if bannerWatcher == nil {
            startBannerWatcher()
        }
        recomputeRunState()
        return true
    }

    // MARK: - User Controls (from Menu Bar)

    public func setPaused(_ paused: Bool) {
        snapshot.isPaused = paused
        if paused {
            debouncer.cancel()
            cancelPendingSwitch()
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
        conversationCooldownUntil.removeAll()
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

    public func setCrossChatEnabled(_ enabled: Bool) {
        snapshot.crossChatEnabled = enabled
        if !enabled {
            cancelPendingSwitch()
        }
        persistUIState()
        syncLog.info("cross-conversation auto-switch \(enabled ? "enabled" : "disabled")")
        if enabled && !snapshot.isPaused {
            scanNow()
        }
    }

    public func setReturnToOriginChat(_ enabled: Bool) {
        snapshot.returnToOriginChat = enabled
        persistUIState()
    }

    public func acknowledgeAlerts() {
        if snapshot.hasUnreadBlockedAlert {
            snapshot.hasUnreadBlockedAlert = false
        }
    }

    public func clearHistoryAndCache() {
        cache.clearAll()
        conversationCooldownUntil.removeAll()
        cancelPendingSwitch()
        snapshot.recentEntries.removeAll()
        snapshot.hasUnreadBlockedAlert = false
        syncLog.info("cleared history, card cache, and cross-chat cooldowns")
    }

    @discardableResult
    public func scanNow() -> Int {
        guard isTrustedAXClient(prompt: false) else {
            snapshot.runState = .untrusted
            return 0
        }
        if let monitor, monitor.attachedAppElement != nil {
            return inspectRoots(monitor.activeAndOffSpaceScanRoots())
        }
        if let app = findRunningApp(bundleID: config.bundleID, name: config.appName) {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            return inspectRoots(axAllDiscoverableWindows(of: appEl))
        }
        return 0
    }

    // MARK: - Internal AX Observation & Scanning

    private func startBannerWatcher() {
        let watcher = NotificationBannerWatcher(logger: syncLog) { [weak self] _ in
            guard let self, !self.snapshot.isPaused else { return }
            self.scheduleDebouncedScan()
            // Schedule one gentle follow-up 700ms later in case the sidebar flag badge
            // updates slightly after the macOS notification banner appears.
            self.bannerFollowUpWorkItem?.cancel()
            let followUp = DispatchWorkItem { [weak self] in
                guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
                self.inspectRoots(monitor.activeAndOffSpaceScanRoots())
            }
            self.bannerFollowUpWorkItem = followUp
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: followUp)
        }
        self.bannerWatcher = watcher
        watcher.start()
    }

    private func startMonitor() {
        let procMonitor = AXProcessMonitor(
            config: .init(
                bundleID: config.bundleID,
                appName: config.appName,
                enhanceAccessibility: config.enhanceAccessibility
            ),
            logger: syncLog,
            onAttach: { [weak self] _, _ in
                guard let self else { return }
                self.recomputeRunState()
                if !self.snapshot.isPaused {
                    self.scheduleDebouncedScan()
                }
            },
            onDetach: { [weak self] _ in
                guard let self else { return }
                self.debouncer.cancel()
                self.cancelPendingSwitch()
                self.cache.clearAll()
                self.conversationCooldownUntil.removeAll()
                self.recomputeRunState()
            },
            onSpaceChange: { [weak self] in
                guard let self, !self.snapshot.isPaused else { return }
                self.scheduleDebouncedScan()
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
            guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
            self.inspectRoots(monitor.activeAndOffSpaceScanRoots())
        }
    }

    @discardableResult
    private func inspectRoots(_ roots: [AXUIElement]) -> Int {
        guard !roots.isEmpty else { return 0 }

        var effectivePolicy = basePolicy
        effectivePolicy.mode = (snapshot.mode == .strict) ? .strictAllowlist : .standard
        let guardrail = CommandGuardrail(policy: effectivePolicy)
        let reader = LiveAXTreeReader()
        let scanner = CardScanner(
            reader: reader,
            config: ScanConfig(
                nodeBudget: config.nodeBudget,
                requirePairedDenyButton: !config.allowWithoutDeny
            )
        )

        // Priority 1: Always inspect currently visible conversation(s) for an Approval Card first.
        var handled = 0
        var blockedInCurrentPass = false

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
                    // Record long cooldown on this conversation so we never switch-loop on a blocked command,
                    // and STAY on this conversation so the user sees the blocked command right away.
                    setConversationCooldown(activeSwitch.targetTitle, seconds: 600)
                    cancelPendingSwitch()
                }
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
                    if let activeSwitch = pendingSwitch {
                        setConversationCooldown(activeSwitch.targetTitle, seconds: 60)
                        let originToRestore = activeSwitch.originTitle
                        let targetDone = activeSwitch.targetTitle
                        cancelPendingSwitch()
                        maybeReturnToOriginConversation(originTitle: originToRestore, fromTarget: targetDone)
                    }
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

                        if let activeSwitch = pendingSwitch {
                            setConversationCooldown(activeSwitch.targetTitle, seconds: 6)
                            let originToRestore = activeSwitch.originTitle
                            let targetDone = activeSwitch.targetTitle
                            cancelPendingSwitch()
                            maybeReturnToOriginConversation(originTitle: originToRestore, fromTarget: targetDone)
                        }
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

        // Priority 2: If no card was acted on in the active conversation AND we are not already
        // mid-switch (waiting for a slow conversation load), scan Sidebar for orange-flagged background chats!
        if handled == 0 && !blockedInCurrentPass && snapshot.crossChatEnabled && pendingSwitch == nil {
            attemptCrossConversationSwitchIfNeeded(roots: roots, reader: reader)
        }

        return handled
    }

    // MARK: - Cross-Conversation Slow-Switch Coordinator

    private func attemptCrossConversationSwitchIfNeeded(
        roots: [AXUIElement],
        reader: LiveAXTreeReader
    ) {
        let sidebarScanner = SidebarScanner(reader: reader)
        let now = Date()
        pruneConversationCooldowns(now: now)

        for root in roots {
            let scan = sidebarScanner.scanSidebar(in: AXNodeRef(root))
            guard let targetItem = scan.flaggedBackgroundConversations.first(where: { item in
                !isConversationInCooldown(item.cleanTitle, now: now)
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

            // Prevent repeated rapid clicking on the same sidebar row while loading
            setConversationCooldown(targetItem.cleanTitle, seconds: 12)

            let pressErr = axPerformPress(targetItem.pressTarget.element)
            guard pressErr == .success else {
                syncLog.warn(
                    "cross-chat sidebar AXPress failed (\(pressErr.rawValue)) for \(q(targetItem.cleanTitle))"
                )
                continue
            }

            let session = PendingCrossChatSwitch(
                targetTitle: targetItem.cleanTitle,
                originTitle: originTitle,
                startedAt: now
            )
            pendingSwitch = session
            snapshot.activeCrossChatTarget = targetItem.cleanTitle

            syncLog.info(
                "CROSS-CHAT switching to flagged conversation \(q(targetItem.cleanTitle)) (origin=\(q(originTitle ?? "none")))"
            )

            // Schedule bounded progressive probes (0.5s .. 7.0s) to handle slow conversation hydration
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
                    let acted = self.inspectRoots(roots)

                    // If this was the final 7.0s probe and still no approval card appeared (e.g. the
                    // flagged conversation is asking a plain-text / multiple-choice question rather
                    // than a Run Command card), record a 3-minute cooldown and restore origin chat.
                    if isLastProbe, acted == 0, self.pendingSwitch === session {
                        self.syncLog.info(
                            "CROSS-CHAT timeout (7.0s) without Run Command card in \(q(session.targetTitle)); cooling down 180s"
                        )
                        self.setConversationCooldown(session.targetTitle, seconds: 180)
                        let originToRestore = session.originTitle
                        let timedOutTarget = session.targetTitle
                        self.cancelPendingSwitch()
                        self.maybeReturnToOriginConversation(
                            originTitle: originToRestore,
                            fromTarget: timedOutTarget
                        )
                    }
                }
                session.retryItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }

            // Switch at most one flagged conversation at a time; once resolved, remaining ones
            // will be picked up cleanly on the next event/return pass.
            break
        }
    }

    private func maybeReturnToOriginConversation(originTitle: String?, fromTarget: String) {
        guard snapshot.returnToOriginChat,
              let originTitle,
              !originTitle.isEmpty,
              !ConversationTitleMatcher.titlesMatch(originTitle, fromTarget) else {
            return
        }

        returnSwitchWorkItem?.cancel()
        // Wait 450ms after clicking Allow so Gemini dispatches the approval RPC cleanly before switching back.
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.snapshot.isPaused, let monitor = self.monitor else { return }
            let sidebarScanner = SidebarScanner(reader: LiveAXTreeReader())
            for root in monitor.activeAndOffSpaceScanRoots() {
                if let originRow = sidebarScanner.findConversationRow(
                    matchingTitle: originTitle,
                    in: AXNodeRef(root)
                ), !originRow.isSelected {
                    let err = axPerformPress(originRow.pressTarget.element)
                    if err == .success {
                        self.syncLog.info("CROSS-CHAT restored origin conversation \(q(originTitle))")
                    }
                    break
                }
            }
        }
        returnSwitchWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: item)
    }

    private func cancelPendingSwitch() {
        pendingSwitch?.cancelRetries()
        pendingSwitch = nil
        snapshot.activeCrossChatTarget = nil
    }

    private func conversationKey(_ title: String) -> String {
        ConversationTitleMatcher.stripTrailingEllipsis(title).lowercased()
    }

    private func setConversationCooldown(_ title: String, seconds: TimeInterval, now: Date = Date()) {
        conversationCooldownUntil[conversationKey(title)] = now.addingTimeInterval(seconds)
    }

    private func isConversationInCooldown(_ title: String, now: Date = Date()) -> Bool {
        let key = conversationKey(title)
        for (storedKey, until) in conversationCooldownUntil where until > now {
            if storedKey == key || ConversationTitleMatcher.titlesMatch(storedKey, key) {
                return true
            }
        }
        return false
    }

    private func pruneConversationCooldowns(now: Date) {
        conversationCooldownUntil = conversationCooldownUntil.filter { $0.value > now }
    }

    // MARK: - Testing & Helpers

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
            showCountInMenuBar: snapshot.showCountInMenuBar,
            crossChatEnabled: snapshot.crossChatEnabled,
            returnToOriginChat: snapshot.returnToOriginChat
        )
        state.save()
    }
}
