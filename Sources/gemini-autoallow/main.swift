import AppKit
import ApplicationServices
import Darwin
import Foundation
import GeminiAutoAllowCore

// gemini-autoallow: zero-polling macOS Menu Bar agent + headless CLI for Gemini Run Command cards.

struct DaemonOptions {
    var bundleID: String? = defaultGeminiBundleID
    var appName: String? = defaultGeminiAppName
    var debounceMs: Int = 300
    var nodeBudget: Int = 600
    var modeOverride: OperatingMode?
    var runOnce: Bool = false
    var headless: Bool = false
    var verifyUI: Bool = false
    var enhance: Bool = false
    var promptTrust: Bool = false
    var allowWithoutDeny: Bool = false
    var showHelp: Bool = false

    static func parse(_ args: [String]) throws -> DaemonOptions {
        var o = DaemonOptions()
        var i = 0

        func nextValue(for flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw NSError(
                    domain: "gemini-autoallow",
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
            case "--debounce-ms":
                let raw = try nextValue(for: arg)
                guard let val = Int(raw), val >= 10, val <= 10_000 else {
                    throw NSError(
                        domain: "gemini-autoallow",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "--debounce-ms must be between 10 and 10000: \(raw)"]
                    )
                }
                o.debounceMs = val
            case "--node-budget":
                let raw = try nextValue(for: arg)
                guard let val = Int(raw), val >= 20, val <= 10_000 else {
                    throw NSError(
                        domain: "gemini-autoallow",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "--node-budget must be between 20 and 10000: \(raw)"]
                    )
                }
                o.nodeBudget = val
            case "--strict":
                o.modeOverride = .strict
            case "--dry-run":
                o.modeOverride = .dryRun
            case "--standard":
                o.modeOverride = .standard
            case "--once":
                o.runOnce = true
            case "--headless":
                o.headless = true
            case "--verify-ui":
                o.verifyUI = true
            case "--enhance":
                o.enhance = true
            case "--prompt-trust":
                o.promptTrust = true
            case "--allow-without-deny":
                o.allowWithoutDeny = true
            case "-h", "--help":
                o.showHelp = true
            default:
                if arg.hasPrefix("-psn_") {
                    break
                }
                throw NSError(
                    domain: "gemini-autoallow",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "unknown argument: \(arg)"]
                )
            }
            i += 1
        }
        return o
    }

    static let usage = """
    Usage: gemini-autoallow [options]
      (Default: launches native macOS Menu Bar status item with 0% idle CPU)

      --headless             Run without Menu Bar icon (background CLI daemon mode)
      --once                 Scan currently open Gemini windows once and exit
      --standard             Start in standard mode (high-risk blocklist)
      --strict               Start in strict mode (safe executable allowlist + blocklist)
      --dry-run              Start in dry-run mode (evaluate & log without clicking Allow)
      --bundle-id <id>       Target bundle ID (default: com.google.GeminiMacOS)
      --app <name>           Target localized app name instead of bundle ID
      --debounce-ms <ms>     Trailing debounce window in ms (default: 300)
      --node-budget <n>      Max AX nodes inspected per debounced check (default: 600)
      --enhance              Enable AXEnhancedUserInterface=true on target app (off by default)
      --prompt-trust         Trigger macOS Accessibility permission prompt if untrusted
      --allow-without-deny   Do not require a paired Deny/Cancel button in the card container
      -h, --help             Show this help
    """
}

let syncLog = SyncLogger()
let options: DaemonOptions
do {
    options = try DaemonOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    syncLog.error(error.localizedDescription)
    print(DaemonOptions.usage)
    exit(1)
}

if options.showHelp {
    print(DaemonOptions.usage)
    exit(0)
}

let engineConfig = AutoAllowEngine.Config(
    bundleID: options.bundleID,
    appName: options.appName,
    debounceMs: options.debounceMs,
    nodeBudget: options.nodeBudget,
    enhanceAccessibility: options.enhance,
    allowWithoutDeny: options.allowWithoutDeny,
    persistPreferences: !(options.runOnce || options.verifyUI)
)
let engine = AutoAllowEngine(
    config: engineConfig,
    initialMode: options.modeOverride,
    syncLog: syncLog
)

// 1. Single-pass CLI mode
if options.runOnce {
    guard engine.refreshTrustAndAttachment(promptTrust: options.promptTrust) else {
        syncLog.error("Accessibility permission not granted. Re-run with --prompt-trust or enable in System Settings.")
        exit(2)
    }
    let count = engine.scanNow()
    syncLog.info("single-pass scan finished: \(count) actionable card(s)")
    exit(0)
}

// Terminate any stale/duplicate GeminiAutoAllow instances so only one Menu Bar icon exists.
func terminateStaleInstances() {
    let myPID = getpid()
    for running in NSWorkspace.shared.runningApplications
    where running.bundleIdentifier == "io.local.gemini-autoallow" && running.processIdentifier != myPID {
        syncLog.info("terminating stale instance pid=\(running.processIdentifier)")
        if !running.terminate() {
            _ = running.forceTerminate()
        }
    }
}

// 2. Headless CLI daemon mode
if options.headless {
    guard engine.refreshTrustAndAttachment(promptTrust: options.promptTrust) else {
        syncLog.error("Accessibility permission not granted. Re-run with --prompt-trust or enable in System Settings.")
        exit(2)
    }
    terminateStaleInstances()
    syncLog.info("gemini-autoallow started in headless mode (\(engine.snapshot.mode.rawValue))")
    engine.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let shutdown: () -> Void = {
        syncLog.info("shutting down cleanly")
        engine.stop()
        CFRunLoopStop(CFRunLoopGetMain())
    }
    sigint.setEventHandler(handler: shutdown)
    sigterm.setEventHandler(handler: shutdown)
    sigint.resume()
    sigterm.resume()

    CFRunLoopRun()
    exit(0)
}

// 3. Default Menu Bar Agent mode (NSStatusItem, hidden from Dock via .accessory policy).
// CRITICAL: NSApplication.delegate is `weak`! Hold a global strong reference so `-O` release
// optimization never deallocates MenuBarController before `app.run()` enters the main loop.
@MainActor var retainedMenuController: MenuBarController?

if options.promptTrust {
    _ = isTrustedAXClient(prompt: true)
}

MainActor.assumeIsolated {
    if !options.verifyUI {
        terminateStaleInstances()
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let controller = MenuBarController(engine: engine)
    retainedMenuController = controller
    app.delegate = controller

    DispatchQueue.main.async {
        if options.verifyUI {
            let result = controller.verifyMenuStructureAndReport()
            syncLog.info("VERIFY-UI result: button=\(result.hasButton) menuItems=\(result.itemCount)")
            let code: Int32 = (result.hasButton && result.itemCount >= 8) ? 0 : 3
            exit(code)
        } else {
            controller.ensureStarted()
        }
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let shutdown: () -> Void = {
        syncLog.info("received termination signal, quitting Menu Bar agent")
        app.terminate(nil)
    }
    sigint.setEventHandler(handler: shutdown)
    sigterm.setEventHandler(handler: shutdown)
    sigint.resume()
    sigterm.resume()

    syncLog.info("gemini-autoallow Menu Bar agent started (pid=\(getpid()))")
    withExtendedLifetime(controller) {
        app.run()
    }
}
