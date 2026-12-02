import Dispatch
import Foundation

/// Event-driven trailing debouncer with zero steady-state timers.
/// Schedules a one-shot DispatchWorkItem only when an AX signal arrives, and
/// cancels any in-flight work item when coalescing rapid layout notifications.
public final class DebounceScheduler {
    private let queue: DispatchQueue
    private let delayMilliseconds: Int
    private var pendingWorkItem: DispatchWorkItem?

    public init(delayMilliseconds: Int = 300, queue: DispatchQueue = .main) {
        self.delayMilliseconds = max(10, delayMilliseconds)
        self.queue = queue
    }

    public func schedule(_ action: @escaping () -> Void) {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingWorkItem = nil
            action()
        }
        pendingWorkItem = item
        queue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds), execute: item)
    }

    public func cancel() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }
}

// MARK: - Synchronized line logger (prevents torn stdout lines)

public final class SyncLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public init() {
        setvbuf(stdout, nil, _IONBF, 0)
    }

    public func info(_ message: String) {
        write(level: "INFO", message)
    }

    public func warn(_ message: String) {
        write(level: "WARN", message)
    }

    public func error(_ message: String) {
        write(level: "ERROR", message)
    }

    public func raw(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private func write(level: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(formatter.string(from: Date()))] [\(level)] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }
}
