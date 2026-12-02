import AppKit
import ApplicationServices
import Foundation
import GeminiAutoAllowCore

// ax-probe: zero-polling event-driven observability for Gemini approval cards.
// - No repeating heartbeat timers; hooks windows on demand via AXWindowCreated + NSWorkspace.
// - Deduplicates watched AX nodes so AXError -25209 never spams stdout.
// - Coalesces layout/window bursts via 300ms trailing debounce to inspect candidate cards safely.

struct ProbeOptions {
    var bundleID: String? = defaultGeminiBundleID
    var appName: String? = defaultGeminiAppName
    var seconds: Int = 300
    var enhance: Bool = false
    var inspectCards: Bool = true
    var nodeBudget: Int = 600
    var showHelp: Bool = false

    static func parse(_ args: [String]) throws -> ProbeOptions {
        var o = ProbeOptions()
        var i = 0

        func nextValue(for flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw NSError(
                    domain: "ax-probe",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "missing value after \(flag)"]
                )
            }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--bundle-id":
                o.bundleID = try nextValue(for: arg)
            case "--app":
                o.appName = try nextValue(for: arg)
                o.bundleID = nil
            case "--seconds":
                let raw = try nextValue(for: arg)
                guard let val = Int(raw), val > 0 else {
                    throw NSError(
                        domain: "ax-probe",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "invalid positive integer for --seconds: \(raw)"]
                    )
                }
                o.seconds = val
            case "--node-budget":
                let raw = try nextValue(for: arg)
                guard let val = Int(raw), val > 0 else {
                    throw NSError(
                        domain: "ax-probe",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "invalid positive integer for --node-budget: \(raw)"]
                    )
                }
                o.nodeBudget = val
            case "--enhance":
                o.enhance = true
            case "--no-card-scan":
                o.inspectCards = false
            case "-h", "--help":
                o.showHelp = true
            default:
                throw NSError(
                    domain: "ax-probe",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "unknown argument: \(arg)"]
                )
            }
            i += 1
        }
        return o
    }

    static let usage = """
    Usage: ax-probe [options]
      --bundle-id <id>     Target bundle identifier (default: com.google.GeminiMacOS)
      --app <name>         Target localized app name instead of bundle ID
      --seconds <n>        Duration to observe in seconds (default: 300)
      --node-budget <n>    Max nodes per debounced tail-first card scan (default: 600)
      --enhance            Set AXEnhancedUserInterface=true on target app
      --no-card-scan       Log raw AX events only without debounced card inspection
      -h, --help           Show this help
    """
}

final class ProbeStats {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var cardsDetected = 0

    func increment(_ notification: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        counts[notification, default: 0] += 1
        return counts[notification]!
    }

    func recordCard() {
        lock.lock()
        defer { lock.unlock() }
        cardsDetected += 1
    }

    func dumpSummary(to logger: SyncLogger) {
        lock.lock()
        defer { lock.unlock() }
        let total = counts.values.reduce(0, +)
        logger.raw("--- summary: \(total) event(s), \(cardsDetected) card snapshot(s) ---")
        for (name, count) in counts.sorted(by: { $0.value > $1.value }) {
            logger.raw("  \(count) × \(name)")
        }
    }
}

let logger = SyncLogger()
let options: ProbeOptions
do {
    options = try ProbeOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    logger.error(error.localizedDescription)
    print(ProbeOptions.usage)
    exit(1)
}

if options.showHelp {
    print(ProbeOptions.usage)
    exit(0)
}

guard isTrustedAXClient(prompt: false) else {
    logger.error("not a trusted accessibility client (grant Accessibility to your terminal / binary)")
    exit(2)
}

let stats = ProbeStats()
let debouncer = DebounceScheduler(delayMilliseconds: 300)
let scanner = CardScanner(
    reader: LiveAXTreeReader(),
    config: ScanConfig(nodeBudget: options.nodeBudget)
)
let guardrail = CommandGuardrail(policy: .loadDefault())
var seenFingerprints = Set<String>()

var monitorRef: AXProcessMonitor?
let monitor = AXProcessMonitor(
    config: .init(
        bundleID: options.bundleID,
        appName: options.appName,
        enhanceAccessibility: options.enhance
    ),
    logger: logger,
    onAttach: { _, appEl in
        logger.info("AXEnhancedUserInterface=\(String(describing: enhancedUserInterface(appEl)))")
    },
    onDetach: { _ in
        debouncer.cancel()
        seenFingerprints.removeAll()
    },
    onNotification: { _, notification, element in
        let n = stats.increment(notification)
        let desc = describeNode(element)
        var directMarker = ""
        if let label = nodeLabel(element), ButtonKind.isAllowLabel(label) {
            directMarker = " ★ DIRECT-ALLOW-NODE"
        }
        logger.raw("EVENT #\(n) \(notification) node=\(desc)\(directMarker)")

        guard options.inspectCards else { return }
        if notification == (kAXLayoutChangedNotification as String)
            || notification == (kAXWindowCreatedNotification as String)
            || notification == (kAXFocusedWindowChangedNotification as String)
            || !directMarker.isEmpty {
            debouncer.schedule {
                guard let appEl = monitorRef?.attachedAppElement else { return }
                for win in axWindows(appEl) {
                    if let card = scanner.scanWindow(AXNodeRef(win)) {
                        guard seenFingerprints.insert(card.fingerprint).inserted else { continue }
                        stats.recordCard()
                        let verdict = guardrail.evaluate(cardTexts: card.extractedTexts)
                        logger.info(
                            "★ CARD-FOUND fp=\(card.fingerprint) visited=\(card.visitedNodes) pairedDeny=\(card.hasPairedDeny) button=\(q(card.buttonLabel)) verdict=\(verdict) text=\(q(truncate(card.commandText, 160)))"
                        )
                    }
                }
            }
        }
    }
)
monitorRef = monitor

logger.info(
    "ax-probe start: bundle=\(options.bundleID ?? "nil") app=\(options.appName ?? "nil") seconds=\(options.seconds) enhance=\(options.enhance)"
)
monitor.start()

DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(options.seconds)) {
    logger.info("time limit reached (\(options.seconds)s)")
    CFRunLoopStop(CFRunLoopGetMain())
}

signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler {
    logger.info("received SIGINT, stopping")
    CFRunLoopStop(CFRunLoopGetMain())
}
sigintSource.resume()

CFRunLoopRun()

if let appEl = monitor.attachedAppElement {
    logger.info("AXEnhancedUserInterface at exit: \(String(describing: enhancedUserInterface(appEl)))")
}
monitor.stop()
stats.dumpSummary(to: logger)
