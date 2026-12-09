import Foundation

/// Serializes file I/O off the main thread and keeps only the latest snapshot
/// during a burst of updates. Mutable state belongs exclusively to `queue`.
final class CoalescingFileWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.gps.reconstruction.file-writer", qos: .utility)
    private let delay: DispatchTimeInterval
    private let write: @Sendable (Data) throws -> Void
    private let onFailure: @Sendable () -> Void
    private var pending: Data?
    private var lastWritten: Data?
    private var scheduled = false
    private var scheduledDeadline: DispatchTime?
    private var generation: UInt64 = 0

    init(delay: DispatchTimeInterval = .milliseconds(200),
         write: @escaping @Sendable (Data) throws -> Void,
         onFailure: @escaping @Sendable () -> Void = {}) {
        self.delay = delay
        self.write = write
        self.onFailure = onFailure
    }

    convenience init(url: URL, onFailure: @escaping @Sendable () -> Void = {}) {
        self.init(write: { data in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }, onFailure: onFailure)
    }

    /// Queues `data` for writing after `delay` (default: the writer's own delay).
    /// A burst coalesces into one write. A later request with an earlier deadline
    /// pulls the pending write forward; a later deadline never postpones it.
    func schedule(_ data: Data, delay requested: DispatchTimeInterval? = nil) {
        let delay = requested ?? self.delay
        queue.async {
            self.pending = data
            let deadline = DispatchTime.now() + delay
            if self.scheduled, let current = self.scheduledDeadline, current <= deadline { return }
            self.scheduled = true
            self.scheduledDeadline = deadline
            self.generation &+= 1
            let generation = self.generation
            self.queue.asyncAfter(deadline: deadline) {
                // A superseded (earlier-rescheduled) timer does nothing.
                guard self.scheduled, self.generation == generation else { return }
                self.scheduled = false
                self.scheduledDeadline = nil
                self.writePending()
            }
        }
    }

    /// Waits for all previously submitted snapshots without blocking the caller.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.writePending()
                continuation.resume()
            }
        }
    }

    private func writePending() {
        guard let data = pending else { return }
        pending = nil
        guard data != lastWritten else { return }
        do {
            try write(data)
            lastWritten = data
        } catch {
            // A later submission of the same snapshot must be allowed to retry.
            onFailure()
        }
    }
}
