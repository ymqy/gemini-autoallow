import AppKit
import ApplicationServices
import Foundation

/// Zero-polling observer on macOS Notification Center (`com.apple.notificationcenterui`).
/// Detects Gemini's `"Task needs your input"` / `"Needs input: ..."` notification banners
/// WITHOUT clicking the banner (avoiding focus theft or Space jumps), waking up the
/// cross-conversation scanner immediately when a background task requests approval.
public final class NotificationBannerWatcher {
    private static let notificationCenterBundleID = "com.apple.notificationcenterui"

    private let logger: SyncLogger
    private let onNeedsInputBanner: (String) -> Void
    private var monitor: AXProcessMonitor?
    private let debouncer = DebounceScheduler(delayMilliseconds: 200)
    private var lastBannerFingerprint: String?
    private var lastBannerTime: Date = .distantPast

    public init(
        logger: SyncLogger,
        onNeedsInputBanner: @escaping (String) -> Void
    ) {
        self.logger = logger
        self.onNeedsInputBanner = onNeedsInputBanner
    }

    deinit {
        stop()
    }

    public func start() {
        guard monitor == nil else { return }
        let procMonitor = AXProcessMonitor(
            config: .init(
                bundleID: Self.notificationCenterBundleID,
                appName: "NotificationCenter",
                enhanceAccessibility: false,
                containerDepth: 2,
                containerBudget: 40
            ),
            logger: logger,
            onNotification: { [weak self] _, notification, _ in
                guard let self else { return }
                if notification == (kAXWindowCreatedNotification as String)
                    || notification == (kAXLayoutChangedNotification as String) {
                    self.debouncer.schedule { [weak self] in
                        self?.inspectNotificationBanners()
                    }
                }
            }
        )
        self.monitor = procMonitor
        procMonitor.start()
    }

    public func stop() {
        debouncer.cancel()
        monitor?.stop()
        monitor = nil
    }

    private func inspectNotificationBanners() {
        guard let roots = monitor?.activeAndOffSpaceScanRoots(), !roots.isEmpty else { return }
        for root in roots {
            let texts = collectBannerTexts(from: root, budget: 50)
            guard !texts.isEmpty else { continue }
            let joined = texts.joined(separator: " | ")
            if Self.matchesGeminiNeedsInputBanner(texts: texts) {
                let now = Date()
                if joined == lastBannerFingerprint, now.timeIntervalSince(lastBannerTime) < 4.0 {
                    continue
                }
                lastBannerFingerprint = joined
                lastBannerTime = now
                logger.info("detected 'Needs input' notification banner: \(q(truncate(joined, 100)))")
                onNeedsInputBanner(joined)
            }
        }
    }

    public static func matchesGeminiNeedsInputBanner(texts: [String]) -> Bool {
        let combined = texts.joined(separator: "\n").lowercased()
        if combined.contains("task needs your input")
            || combined.contains("needs input:")
            || combined.contains("gemini needs your input")
            || combined.contains("需要你输入内容才能继续")
            || combined.contains("需要你的批准") {
            return true
        }
        return false
    }

    private func collectBannerTexts(from root: AXUIElement, budget: Int) -> [String] {
        var remaining = budget
        var results: [String] = []
        var seen = Set<String>()

        func walk(_ el: AXUIElement) {
            guard remaining > 0 else { return }
            remaining -= 1
            for attr in [kAXTitleAttribute as String, kAXValueAttribute as String, kAXDescriptionAttribute as String] {
                if let val = axString(el, attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !val.isEmpty,
                   seen.insert(val).inserted {
                    results.append(val)
                }
            }
            for child in axChildren(el) {
                walk(child)
            }
        }

        walk(root)
        return results
    }
}
