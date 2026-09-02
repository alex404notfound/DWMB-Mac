import Foundation

/// Server reachability as one state, derived from calls the controller already makes (forwards,
/// heartbeats, registration attempts) — no polling of its own, no I/O. Owned and driven by
/// `ClientController` on the main actor; the transitions it returns are what fire the alerts.
///
/// "Reachable" means the server answered at all. A 4xx counts as reachable: a rejected token is
/// a registration problem, not an outage, and the controller handles it separately.
public struct ServerHealthMonitor: Equatable, Sendable {
    public enum State: Equatable, Sendable { case unknown, online, offline(since: Date) }
    public enum Transition: Equatable, Sendable { case wentDown(since: Date), cameUp(at: Date) }

    public private(set) var state: State = .unknown

    public init() {}

    /// Feeds one outcome in; returns the transition it caused, if any. No debounce on purpose: a
    /// failed forward means a wallop already went to backup, which the user should hear about, and
    /// the next successful heartbeat or forward brings the state straight back.
    @discardableResult
    public mutating func report(reachable: Bool, at date: Date = Date()) -> Transition? {
        switch (state, reachable) {
        case (.online, true), (.offline, false):
            return nil
        case (.unknown, true):
            state = .online
            return nil
        case (.unknown, false), (.online, false):
            state = .offline(since: date)
            return .wentDown(since: date)
        case (.offline, true):
            state = .online
            return .cameUp(at: date)
        }
    }
}
