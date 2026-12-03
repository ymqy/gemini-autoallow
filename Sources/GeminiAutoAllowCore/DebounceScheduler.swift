import Darwin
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

// MARK: - Synchronized line logger (prevents torn stdout lines + mirrors to file when stdout is /dev/null)

public final class SyncLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let mirrorHandle: FileHandle?
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public init(mirrorFileURL: URL? = nil) {
        setvbuf(stdout, nil, _IONBF, 0)
        self.mirrorHandle = Self.openMirrorHandleIfNeeded(mirrorFileURL)
    }

    deinit {
        try? mirrorHandle?.close()
    }

    private static func openMirrorHandleIfNeeded(_ url: URL?) -> FileHandle? {
        guard let url else { return nil }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return nil }

        // Skip mirroring when launchd StandardOutPath already redirects stdout to the exact same file.
        var outStat = stat()
        var fileStat = stat()
        if fstat(STDOUT_FILENO, &outStat) == 0,
           fstat(fd, &fileStat) == 0,
           outStat.st_dev == fileStat.st_dev,
           outStat.st_ino == fileStat.st_ino {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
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
        emit("[\(formatter.string(from: Date()))] \(message)\n")
    }

    private func write(level: String, _ message: String) {
        emit("[\(formatter.string(from: Date()))] [\(level)] \(message)\n")
    }

    private func emit(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardOutput.write(data)
        try? mirrorHandle?.write(contentsOf: data)
    }
}
