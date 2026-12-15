import AppKit
import Foundation

/// Native macOS Menu Bar controller (`NSStatusItem` + `NSMenuDelegate`).
/// Zero steady-state CPU: icon updates only on engine state transitions, and
/// menu items rebuild lazily inside `menuNeedsUpdate(_:)` when clicked.
@MainActor
public final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    public let engine: AutoAllowEngine
    private var statusItem: NSStatusItem?
    public let menu = NSMenu()
    private var initialized = false
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public init(engine: AutoAllowEngine) {
        self.engine = engine
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        ensureStarted()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ensureStarted()
        statusItem?.button?.performClick(nil)
        return false
    }

    public func ensureStarted() {
        guard !initialized else { return }
        initialized = true

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        self.statusItem = item

        engine.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.renderStatusBarButton(with: state)
            }
        }

        engine.start()
        renderStatusBarButton(with: engine.snapshot)
        let hasButton = (item.button != nil)
        engine.syncLog.info(
            "menu bar status item live: button=\(hasButton) state=\(Self.describeRunState(engine.snapshot.runState)) mode=\(engine.snapshot.mode.rawValue)"
        )
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        self.statusItem = nil
        engine.stop()
    }

    public static func describeRunState(_ state: DaemonRunState) -> String {
        switch state {
        case .untrusted: return "untrusted"
        case .paused: return "paused"
        case .waitingForGemini: return "waitingForGemini"
        case .guarding(let pid): return "guarding(pid=\(pid))"
        }
    }

    // MARK: - Pure presentation mapping (unit-testable without WindowServer)

    public static func presentation(
        for state: EngineSnapshot
    ) -> (symbolName: String, badgeText: String, headline: String, accessibilityLabel: String) {
        if state.hasUnreadBlockedAlert {
            return (
                symbolName: "exclamationmark.shield.fill",
                badgeText: "!",
                headline: statusHeadline(for: state),
                accessibilityLabel: "Gemini AutoAllow：已拦截高危命令，待确认"
            )
        }

        switch state.runState {
        case .untrusted:
            return (
                symbolName: "exclamationmark.shield.fill",
                badgeText: "",
                headline: "🔴 未授予辅助功能权限",
                accessibilityLabel: "Gemini AutoAllow：点击授予辅助功能权限"
            )
        case .paused:
            return (
                symbolName: "pause.circle.fill",
                badgeText: "",
                headline: "⏸ 已暂停自动审批（0% CPU）",
                accessibilityLabel: "Gemini AutoAllow：已暂停"
            )
        case .waitingForGemini:
            return (
                symbolName: "bolt.shield",
                badgeText: "",
                headline: "⚪️ 待机中：等待 Gemini 启动（0% CPU）",
                accessibilityLabel: "Gemini AutoAllow：等待 Gemini 启动"
            )
        case .guarding:
            let symbol: String
            if state.justClickedFlash {
                symbol = "checkmark.shield.fill"
            } else if state.activeCrossChatTarget != nil {
                symbol = "arrow.triangle.2.circlepath"
            } else {
                symbol = "bolt.shield.fill"
            }
            var badge = ""
            if state.mode == .dryRun {
                badge = "演"
            } else if state.showCountInMenuBar && state.allowedCount > 0 {
                badge = "\(state.allowedCount)"
            }
            return (
                symbolName: symbol,
                badgeText: badge,
                headline: statusHeadline(for: state),
                accessibilityLabel: "Gemini AutoAllow：正在守护 Gemini"
            )
        }
    }

    public static func statusHeadline(for state: EngineSnapshot) -> String {
        switch state.runState {
        case .untrusted:
            return "🔴 未授予辅助功能权限"
        case .paused:
            return "⏸ 已暂停自动审批（0% CPU）"
        case .waitingForGemini:
            return "⚪️ 待机中：等待 Gemini 启动（0% CPU）"
        case .guarding(let pid):
            if let switchingTarget = state.activeCrossChatTarget {
                return "🔄 跨会话切换加载中：\(truncate(switchingTarget, 22))"
            }
            if state.mode == .dryRun {
                return "🔵 演练守护中 · Gemini (PID \(pid))"
            }
            return "🟢 正在守护 Gemini (PID \(pid))"
        }
    }

    // MARK: - Status Bar Icon & Badge Rendering

    private func renderStatusBarButton(with state: EngineSnapshot) {
        guard let item = statusItem, let button = item.button else { return }
        let spec = Self.presentation(for: state)

        item.length = spec.badgeText.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength

        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        if let image = NSImage(systemSymbolName: spec.symbolName, accessibilityDescription: spec.accessibilityLabel)?
            .withSymbolConfiguration(config) {
            image.isTemplate = true
            button.image = image
            button.imagePosition = spec.badgeText.isEmpty ? .imageOnly : .imageLeading
            button.title = spec.badgeText.isEmpty ? "" : " \(spec.badgeText)"
        } else {
            item.length = NSStatusItem.variableLength
            button.image = nil
            button.title = spec.badgeText.isEmpty ? "GA" : "GA \(spec.badgeText)"
        }
        button.appearsDisabled = false
        // Avoid macOS 27.2 MenuBarAgent stuck NSStatusItem tooltip bug (FB25538547).
        button.toolTip = nil
    }

    // MARK: - Instant Menu Construction (0 AX IPC, 0 disk I/O on @MainActor)

    public func menuNeedsUpdate(_ menu: NSMenu) {
        engine.acknowledgeAlerts()
        populateMenu(menu, with: engine.snapshot)
        engine.refreshTrustInBackground()
    }

    public func populateMenu(_ menu: NSMenu, with state: EngineSnapshot) {
        menu.removeAllItems()
        let headline = Self.statusHeadline(for: state)

        // 1. Primary Status Header
        let headerItem = NSMenuItem(title: headline, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        headerItem.attributedTitle = NSAttributedString(
            string: headline,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        menu.addItem(headerItem)

        let statsText = "放行 \(state.allowedCount) · 拦截 \(state.blockedCount)"
            + (state.dryRunCount > 0 ? " · 演练 \(state.dryRunCount)" : "")
            + " · 模式: \(state.mode.shortBadge)"
        let statsItem = NSMenuItem(title: statsText, action: nil, keyEquivalent: "")
        statsItem.isEnabled = false
        menu.addItem(statsItem)

        if state.runState == .untrusted {
            menu.addItem(.separator())
            let grantItem = NSMenuItem(
                title: "授予辅助功能权限…",
                action: #selector(handleGrantAccessibility),
                keyEquivalent: ""
            )
            grantItem.target = self
            menu.addItem(grantItem)
        }

        menu.addItem(.separator())

        // 2. Pause / Resume & One-Shot Scan
        let enableItem = NSMenuItem(
            title: "启用自动审批放行",
            action: #selector(handleToggleEnabled),
            keyEquivalent: "e"
        )
        enableItem.target = self
        enableItem.state = state.isPaused ? .off : .on
        menu.addItem(enableItem)

        let scanNowItem = NSMenuItem(
            title: "立即扫描当前窗口",
            action: #selector(handleScanNow),
            keyEquivalent: "r"
        )
        scanNowItem.target = self
        scanNowItem.isEnabled = (state.runState != .untrusted)
        menu.addItem(scanNowItem)

        // 3. Cross-Conversation Switches
        let crossChatItem = NSMenuItem(
            title: "跨会话自动切换审批（识别小旗与通知）",
            action: #selector(handleToggleCrossChat),
            keyEquivalent: ""
        )
        crossChatItem.target = self
        crossChatItem.state = state.crossChatEnabled ? .on : .off
        menu.addItem(crossChatItem)

        let returnOriginItem = NSMenuItem(
            title: "跨会话放行后自动切回原会话",
            action: #selector(handleToggleReturnOrigin),
            keyEquivalent: ""
        )
        returnOriginItem.target = self
        returnOriginItem.state = state.returnToOriginChat ? .on : .off
        returnOriginItem.isEnabled = state.crossChatEnabled
        menu.addItem(returnOriginItem)

        // 4. Guardrail Mode Submenu
        let modeMenu = NSMenu(title: "安全护栏模式")
        for candidate in OperatingMode.allCases {
            let item = NSMenuItem(
                title: candidate.displayName,
                action: #selector(handleSelectMode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = candidate.rawValue
            item.state = (state.mode == candidate) ? .on : .off
            modeMenu.addItem(item)
        }
        let modeRoot = NSMenuItem(title: "安全护栏模式（\(state.mode.shortBadge)）", action: nil, keyEquivalent: "")
        modeRoot.submenu = modeMenu
        menu.addItem(modeRoot)

        let showCountItem = NSMenuItem(
            title: "在菜单栏显示放行次数",
            action: #selector(handleToggleShowCount),
            keyEquivalent: ""
        )
        showCountItem.target = self
        showCountItem.state = state.showCountInMenuBar ? .on : .off
        menu.addItem(showCountItem)

        menu.addItem(.separator())

        // 5. Recent Activity Feed
        let feedTitle = NSMenuItem(title: "最近审批记录（点击复制详情）", action: nil, keyEquivalent: "")
        feedTitle.isEnabled = false
        menu.addItem(feedTitle)

        if state.recentEntries.isEmpty {
            let emptyItem = NSMenuItem(title: "  暂无审批记录", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for (index, entry) in state.recentEntries.prefix(8).enumerated() {
                let prefixIcon: String
                switch entry.kind {
                case .allowed: prefixIcon = "✓"
                case .blocked: prefixIcon = "⛔"
                case .dryRun: prefixIcon = "🔍"
                case .error: prefixIcon = "⚠️"
                }
                let t = timeFormatter.string(from: entry.timestamp)
                var rowTitle = "\(prefixIcon) \(t)  \(entry.commandPreview)"
                if entry.kind == .blocked {
                    rowTitle += "  [\(truncate(entry.reason, 28))]"
                }
                let entryItem = NSMenuItem(
                    title: rowTitle,
                    action: #selector(handleCopyEntry(_:)),
                    keyEquivalent: ""
                )
                entryItem.target = self
                entryItem.tag = index
                entryItem.toolTip = "命令:\n\(entry.fullCommand)\n\n判定: \(entry.reason)\n(点击复制到剪贴板)"
                menu.addItem(entryItem)
            }

            let clearItem = NSMenuItem(
                title: "清空记录与拦截冷却缓存",
                action: #selector(handleClearHistory),
                keyEquivalent: ""
            )
            clearItem.target = self
            menu.addItem(clearItem)
        }

        menu.addItem(.separator())

        // 6. Config & Logs & Quit
        let openConfigItem = NSMenuItem(
            title: "打开配置目录 (~/.config/gemini-autoallow)",
            action: #selector(handleOpenConfigDir),
            keyEquivalent: ""
        )
        openConfigItem.target = self
        menu.addItem(openConfigItem)

        let openLogsItem = NSMenuItem(
            title: "打开日志目录 (~/.config/gemini-autoallow/logs)",
            action: #selector(handleOpenLogDir),
            keyEquivalent: ""
        )
        openLogsItem.target = self
        menu.addItem(openLogsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 Gemini AutoAllow",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func handleGrantAccessibility() {
        _ = engine.refreshTrustAndAttachment(promptTrust: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleToggleEnabled() {
        engine.togglePaused()
    }

    @objc private func handleScanNow() {
        engine.scanNowInBackground()
    }

    @objc private func handleToggleCrossChat() {
        engine.setCrossChatEnabled(!engine.snapshot.crossChatEnabled)
    }

    @objc private func handleToggleReturnOrigin() {
        engine.setReturnToOriginChat(!engine.snapshot.returnToOriginChat)
    }

    @objc private func handleSelectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = OperatingMode(rawValue: raw) else { return }
        engine.setMode(mode)
    }

    @objc private func handleToggleShowCount() {
        engine.setShowCountInMenuBar(!engine.snapshot.showCountInMenuBar)
    }

    @objc private func handleCopyEntry(_ sender: NSMenuItem) {
        let entries = engine.snapshot.recentEntries
        guard sender.tag >= 0, sender.tag < entries.count else { return }
        let entry = entries[sender.tag]
        let text = """
        [\(entry.kind.rawValue.uppercased())] \(entry.reason)
        \(entry.fullCommand)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func handleClearHistory() {
        engine.clearHistoryAndCache()
    }

    @objc private func handleOpenConfigDir() {
        let dir = realUserHomeDirectory()
            .appendingPathComponent(".config/gemini-autoallow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func handleOpenLogDir() {
        let dir = realUserHomeDirectory()
            .appendingPathComponent(".config/gemini-autoallow/logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func handleQuit() {
        NSApplication.shared.terminate(nil)
    }
}
