import Foundation

/// Regla R (docs/INTERNET_RELAY.md): recuerda qué orígenes se oyen por la red
/// local. Un origen es "activo local" si su última presencia local tiene ≤ 3 s
/// (la presencia sale cada 2 s). El audio de ese origen por internet se descarta.
final class LocalOriginTracker {
    static let maxOrigins = 32
    static let activeWindow: TimeInterval = 3

    private var seen: [UInt32: Date] = [:]
    private let lock = NSLock()
    private let clock: () -> Date

    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }

    func noteLocalPresence(origin: UInt32) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if seen[origin] == nil, seen.count >= Self.maxOrigins {
            if let oldest = seen.min(by: { $0.value < $1.value })?.key { seen[oldest] = nil }
        }
        seen[origin] = now
    }

    func isActiveLocal(origin: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = seen[origin] else { return false }
        return clock().timeIntervalSince(t) <= Self.activeWindow
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        seen.removeAll()
    }
}
