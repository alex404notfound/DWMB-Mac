import Foundation

/// Watches the FSD payload stream for silence. Idle until the first ping, so a capture that never
/// sees VATSIM traffic never raises anything; after traffic, `threshold` without a ping means the
/// connection is gone (pilots send position every 5 s, ATC every 15 s — 30 s is conclusive).
///
/// `ping()` is called from the libpcap reader thread for every payload-bearing packet, so it only
/// stamps state under the lock — no allocation, no callback. Both callbacks fire from the private
/// checker task instead: a single callback source means `onLost`/`onRestored` can never race each
/// other into the wrong order, at the cost of restored being noticed up to one `checkInterval`
/// late. Callers wanting main-actor delivery hop in the callback (see `ClientController`).
public final class ConnectionWatchdog: @unchecked Sendable {
    private enum State { case idle, active, lost }

    private let thresholdSeconds: TimeInterval
    private let onLost: @Sendable (Date) -> Void
    private let onRestored: @Sendable (Date) -> Void

    private let lock = NSLock()
    private var state: State = .idle
    private var lastSeen = Date.distantPast
    private var checker: Task<Void, Never>?

    public init(threshold: Duration = .seconds(30), checkInterval: Duration = .seconds(5),
                onLost: @escaping @Sendable (Date) -> Void,
                onRestored: @escaping @Sendable (Date) -> Void) {
        self.thresholdSeconds = Double(threshold.components.seconds)
            + Double(threshold.components.attoseconds) / 1e18
        self.onLost = onLost
        self.onRestored = onRestored
        // `[weak self]` so a watchdog dropped without stop() lets the loop wake, see nil and exit
        // — the same shape as MessagePipeline's consumer. The interval is a plain local because
        // reading it through `self?` would end the loop's usefulness before its first sleep.
        checker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                if Task.isCancelled { break }
                guard let self else { break }
                self.tick()
            }
        }
    }

    /// A watchdog dropped mid-session must not leave its checker running — mirrors
    /// `HeartbeatHandle` / `PacketCapture.deinit { stop() }`.
    deinit { stop() }

    public func ping(at date: Date = Date()) {
        lock.lock()
        if state == .idle { state = .active }
        lastSeen = date
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let task = checker
        checker = nil
        lock.unlock()
        task?.cancel()
    }

    private func tick() {
        var lost: Date?
        var restored: Date?
        lock.lock()
        let age = Date().timeIntervalSince(lastSeen)
        if state == .active, age >= thresholdSeconds {
            state = .lost
            lost = lastSeen
        } else if state == .lost, age < thresholdSeconds {   // a ping landed since we went lost
            state = .active
            restored = lastSeen
        }
        lock.unlock()
        // Outside the lock: the callbacks are foreign code.
        if let lost { onLost(lost) }
        if let restored { onRestored(restored) }
    }
}
