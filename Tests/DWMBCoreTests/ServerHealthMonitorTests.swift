import Foundation
import Testing
@testable import DWMBCore

@Suite struct ServerHealthMonitorTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = Date(timeIntervalSince1970: 1_700_000_060)
    let t2 = Date(timeIntervalSince1970: 1_700_000_120)

    @Test func startsUnknownAndGoesOnlineSilently() {
        var m = ServerHealthMonitor()
        #expect(m.state == .unknown)
        #expect(m.report(reachable: true, at: t0) == nil)
        #expect(m.state == .online)
        #expect(m.report(reachable: true, at: t1) == nil)
    }

    /// Start with the server down: the very first signal is an outage and must alert.
    @Test func unknownToUnreachableFiresDown() {
        var m = ServerHealthMonitor()
        #expect(m.report(reachable: false, at: t0) == .wentDown(since: t0))
        #expect(m.state == .offline(since: t0))
    }

    @Test func eachTransitionFiresExactlyOnce() {
        var m = ServerHealthMonitor()
        m.report(reachable: true, at: t0)
        #expect(m.report(reachable: false, at: t1) == .wentDown(since: t1))
        #expect(m.report(reachable: false, at: t2) == nil)           // still down: no second alert
        #expect(m.state == .offline(since: t1), "the outage start must not slide forward")
        #expect(m.report(reachable: true, at: t2) == .cameUp(at: t2))
        #expect(m.state == .online)
        #expect(m.report(reachable: true, at: t2) == nil)
    }

    @Test func recoveringReArmsForTheNextOutage() {
        var m = ServerHealthMonitor()
        m.report(reachable: false, at: t0)
        m.report(reachable: true, at: t1)
        #expect(m.report(reachable: false, at: t2) == .wentDown(since: t2))
    }
}
