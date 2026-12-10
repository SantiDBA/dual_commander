import Foundation

/// Thread-safe byte counter for a multi-item transfer. Workers (file copier,
/// size pollers) update it from any thread; the UI samples `snapshot()`.
final class TransferProgress: @unchecked Sendable {
    let startedAt: Date
    private let lock = NSLock()
    private var total: Int64 = 0
    private var completed: Int64 = 0   // bytes of finished items
    private var current: Int64 = 0     // bytes of the item in flight
    private var name = ""
    private var index = 0
    private var count = 0
    private var cancelled = false

    init(startedAt: Date = Date()) { self.startedAt = startedAt }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    func setTotal(_ bytes: Int64) { locked { total = max(0, bytes) } }
    func beginItem(name: String, index: Int, count: Int) {
        locked { self.name = name; self.index = index; self.count = count; current = 0 }
    }
    func advance(_ bytes: Int64) { locked { current += bytes } }
    /// Absolute byte count for the item in flight (used by pollers).
    func setCurrent(_ bytes: Int64) { locked { current = max(0, bytes) } }
    func finishItem(size: Int64) { locked { completed += size; current = 0 } }

    var isCancelled: Bool { locked { cancelled } }
    func cancel() { locked { cancelled = true } }

    func snapshot(now: Date = Date()) -> TransferSnapshot {
        locked {
            let raw = completed + current
            return TransferSnapshot(total: total, done: total > 0 ? min(raw, total) : raw,
                                    name: name, index: index, count: count,
                                    elapsed: now.timeIntervalSince(startedAt))
        }
    }
}

struct TransferSnapshot: Equatable, Sendable {
    var total: Int64
    var done: Int64
    var name: String
    var index: Int
    var count: Int
    var elapsed: TimeInterval

    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }

    /// Average throughput; nil until enough time has passed to be meaningful.
    var bytesPerSecond: Double? { elapsed >= 0.5 && done > 0 ? Double(done) / elapsed : nil }

    var eta: TimeInterval? {
        guard total > 0, let bps = bytesPerSecond, bps > 0 else { return nil }
        return Double(total - done) / bps
    }

    var detailText: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        var s = "\(f.string(fromByteCount: done)) of \(f.string(fromByteCount: total))"
        if let bps = bytesPerSecond { s += " · \(f.string(fromByteCount: Int64(bps)))/s" }
        if let eta { s += " · \(Self.formatDuration(eta)) left" }
        return s
    }

    static func formatDuration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
