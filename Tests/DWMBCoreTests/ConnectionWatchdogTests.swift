import Foundation
import Testing
@testable import DWMBCore

/// Locked recorder for watchdog callbacks, which fire off the main actor.
final class WatchdogEvents: @unchecked Sendable {
    enum Event: Equatable { case lost(Date), restored(Date) }
    private let lock = NSLock()
    private var _events: [Event] = []
    var events: [Event] { lock.lock(); defer { lock.unlock() }; return _events }
    func append(_ event: Event) { lock.lock(); _events.append(event); lock.unlock() }
}

/// Serialized for the same reason as ClientControllerTests: several tests assert that nothing
/// happens during a quiet window, and interleaved suites make those windows dishonest.
@Suite(.serialized) @MainActor struct ConnectionWatchdogTests {

    func make(threshold: Duration = .milliseconds(80),
              check: Duration = .milliseconds(10)) -> (ConnectionWatchdog, WatchdogEvents) {
        let events = WatchdogEvents()
        let w = ConnectionWatchdog(threshold: threshold, checkInterval: check,
                                   onLost: { events.append(.lost($0)) },
                                   onRestored: { events.append(.restored($0)) })
        return (w, events)
    }

    /// Idle is timing-proof by construction: with no ping there is no lastSeen to be stale.
    @Test func idleNeverFiresWithoutTraffic() async throws {
        let (w, events) = make()
        defer { w.stop() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.events.isEmpty)
    }

    @Test func silenceAfterTrafficFiresLostOnceWithTheLastSeenDate() async throws {
        let (w, events) = make()
        defer { w.stop() }
        let stamp = Date()
        w.ping(at: stamp)
        #expect(await waitUntil { !events.events.isEmpty })
        #expect(events.events == [.lost(stamp)])
        try await Task.sleep(for: .milliseconds(300))       // ~30 check intervals of extra silence
        #expect(events.events == [.lost(stamp)], "lost must fire once per silence, not per tick")
    }

    /// Regular pings hold the watchdog in `active`. Threshold is generous (500 ms against 50 ms
    /// pings) so a loaded machine cannot fake a silence.
    @Test func regularPingsKeepItQuiet() async throws {
        let (w, events) = make(threshold: .milliseconds(500))
        defer { w.stop() }
        for _ in 0..<6 {
            w.ping()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events.events.isEmpty)
    }

    @Test func trafficAfterLostFiresRestoredAndReArms() async throws {
        let (w, events) = make()
        defer { w.stop() }
        let t1 = Date()
        w.ping(at: t1)
        #expect(await waitUntil { events.events.count == 1 })   // lost(t1)

        let t2 = Date()
        w.ping(at: t2)                                          // traffic resumes
        #expect(await waitUntil { events.events.count == 2 })
        #expect(events.events == [.lost(t1), .restored(t2)])

        // Silence again: the watchdog must have re-armed, not retired.
        #expect(await waitUntil { events.events.count == 3 })
        #expect(events.events == [.lost(t1), .restored(t2), .lost(t2)])
    }

    /// After stop() there is no checker task, so this quiet window is deterministic.
    @Test func stopSilencesTheWatchdog() async throws {
        let (w, events) = make()
        w.ping()
        w.stop()
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.events.isEmpty)
    }

    /// A watchdog dropped without stop() (controller deallocated mid-session) must not keep a
    /// checker task alive firing callbacks — mirrors theHeartbeatDiesWithTheController.
    @Test func theCheckerDiesWithTheWatchdog() async throws {
        let events = WatchdogEvents()
        var w: ConnectionWatchdog? = ConnectionWatchdog(threshold: .milliseconds(80),
                                                        checkInterval: .milliseconds(10),
                                                        onLost: { events.append(.lost($0)) },
                                                        onRestored: { events.append(.restored($0)) })
        w?.ping()
        w = nil
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.events.isEmpty)
    }
}
