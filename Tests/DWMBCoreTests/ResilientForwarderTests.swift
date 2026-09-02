import Foundation
import Testing
@testable import DWMBCore

/// Throws a fixed error on every call.
final class ThrowingForwarder: MessageForwarder, @unchecked Sendable {
    let error: DWMBError
    init(_ error: DWMBError) { self.error = error }
    func forward(_ message: FSDMessage) async throws { throw error }
}

final class OutcomeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _outcomes: [ServerOutcome] = []
    var outcomes: [ServerOutcome] { lock.lock(); defer { lock.unlock() }; return _outcomes }
    func append(_ o: ServerOutcome) { lock.lock(); _outcomes.append(o); lock.unlock() }
}

@Suite(.serialized) @MainActor struct ResilientForwarderTests {
    let ts = Date(timeIntervalSince1970: 1_700_000_000)
    var wallop: FSDMessage { FSDMessage(timestamp: ts, sender: "EGLL_TWR", recipient: "BAW123", message: "contact me") }
    let desc = "EGLL_TWR > BAW123 (2023-11-14 22:13:20Z):\"contact me\" "

    func logger() -> DWMBLogger {
        DWMBLogger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-res-\(UUID().uuidString).txt"))
    }
    func readLog(_ l: DWMBLogger) -> String { (try? String(contentsOf: l.fileURL, encoding: .utf8)) ?? "" }
    func macOnly(_ mac: FakeForwarder) -> BackupChannels { BackupChannels(mac: mac, discord: nil, discordOneShot: nil) }

    @Test func aHealthyServerNeverTouchesBackup() async throws {
        let server = FakeForwarder(), mac = FakeForwarder(), outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: server, backup: macOnly(mac), logger: log) { outcomes.append($0) }
        try await r.forward(wallop)
        #expect(server.sent.count == 1 && mac.sent.isEmpty)
        #expect(outcomes.outcomes == [.ok])
        #expect(readLog(log).isEmpty)
    }

    @Test func anUnreachableServerHandsOffToBackupAndReports() async throws {
        let mac = FakeForwarder(), outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: ThrowingForwarder(.api("[Message forwarding error] offline")),
                                   backup: macOnly(mac), logger: log) { outcomes.append($0) }
        try await r.forward(wallop)                       // does NOT throw: backup took it
        #expect(mac.sent.map(\.message) == ["contact me"])
        #expect(outcomes.outcomes == [.unreachable("[Message forwarding error] offline")])
        #expect(readLog(log).contains("[FORWARD-ERROR] Server forward failed (\(desc)): [Message forwarding error] offline — delivering via backup"))
    }

    /// A 4xx means the server is up but has forgotten us. The wallop still goes to backup — it
    /// would otherwise be lost while the controller re-registers — and the outcome says why.
    @Test func aRejectedForwardStillGoesToBackupAndReportsRejected() async throws {
        let mac = FakeForwarder(), outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: ThrowingForwarder(.forwardRejected(status: 403, body: "unknown token")),
                                   backup: macOnly(mac), logger: log) { outcomes.append($0) }
        try await r.forward(wallop)
        #expect(mac.sent.count == 1)
        #expect(outcomes.outcomes == [.rejected(status: 403, body: "unknown token")])
    }

    /// No backup configured: behaviour is exactly what it was before this feature — the server's
    /// own error reaches the pipeline, which logs and counts it. Nothing extra is logged here.
    @Test func withoutBackupTheOriginalServerErrorIsRethrown() async throws {
        let outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: ThrowingForwarder(.api("[Message forwarding error] nope")),
                                   backup: .none, logger: log) { outcomes.append($0) }
        await #expect(throws: DWMBError.api("[Message forwarding error] nope")) { try await r.forward(wallop) }
        #expect(outcomes.outcomes == [.unreachable("[Message forwarding error] nope")])
        #expect(readLog(log).isEmpty)
    }

    @Test func withoutAServerEverythingGoesToBackupAndNothingIsReported() async throws {
        let mac = FakeForwarder(), outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: nil, backup: macOnly(mac), logger: log) { outcomes.append($0) }
        try await r.forward(wallop)
        #expect(mac.sent.count == 1)
        #expect(outcomes.outcomes.isEmpty)
        #expect(readLog(log).contains("[BACKUP] Forwarding via backup (not registered): \(desc)"))

        let bare = ResilientForwarder(server: nil, backup: .none, logger: log) { outcomes.append($0) }
        await #expect(throws: DWMBError.api("No backup channel available")) { try await bare.forward(wallop) }
    }

    /// The late-registration swap: the next message after `setServer` takes the server path.
    @Test func setServerTakesEffectForTheNextMessage() async throws {
        let server = FakeForwarder(), mac = FakeForwarder(), outcomes = OutcomeLog(), log = logger()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let r = ResilientForwarder(server: nil, backup: macOnly(mac), logger: log) { outcomes.append($0) }
        try await r.forward(wallop)
        r.setServer(server)
        try await r.forward(wallop)
        #expect(mac.sent.count == 1 && server.sent.count == 1)
        r.setServer(nil)
        try await r.forward(wallop)
        #expect(mac.sent.count == 2 && server.sent.count == 1)
        #expect(outcomes.outcomes == [.ok])
    }
}
