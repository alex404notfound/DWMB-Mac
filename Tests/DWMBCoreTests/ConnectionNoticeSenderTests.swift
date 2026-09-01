import Foundation
import Testing
@testable import DWMBCore

/// Scriptable MessageForwarder: fails the next `failuresRemaining` calls, then records successes.
final class FakeForwarder: MessageForwarder, @unchecked Sendable {
    private let lock = NSLock()
    private var _failuresRemaining = 0
    private var _attempts = 0
    private var _sent: [FSDMessage] = []

    var failuresRemaining: Int {
        get { lock.lock(); defer { lock.unlock() }; return _failuresRemaining }
        set { lock.lock(); _failuresRemaining = newValue; lock.unlock() }
    }
    var attempts: Int { lock.lock(); defer { lock.unlock() }; return _attempts }
    var sent: [FSDMessage] { lock.lock(); defer { lock.unlock() }; return _sent }

    func forward(_ message: FSDMessage) async throws {
        let fail: Bool = {
            lock.lock(); defer { lock.unlock() }
            _attempts += 1
            if _failuresRemaining > 0 { _failuresRemaining -= 1; return true }
            _sent.append(message)
            return false
        }()
        if fail { throw DWMBError.api("[Message forwarding error] offline") }
    }
}

func notice(_ text: String) -> FSDMessage {
    FSDMessage(timestamp: Date(), sender: "DWMB", recipient: "BAW123", message: text)
}

extension String {
    func occurrences(of needle: String) -> Int { components(separatedBy: needle).count - 1 }
}

@Suite(.serialized) @MainActor struct ConnectionNoticeSenderTests {

    func make(_ forwarder: FakeForwarder) -> (ConnectionNoticeSender, DWMBLogger) {
        let logger = DWMBLogger(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("dwmb-notice-\(UUID().uuidString).txt"))
        return (ConnectionNoticeSender(forwarder: forwarder, logger: logger,
                                       retryInterval: .milliseconds(10)), logger)
    }

    func readLog(_ logger: DWMBLogger) -> String {
        (try? String(contentsOf: logger.fileURL, encoding: .utf8)) ?? ""
    }

    /// The clean path stays silent: no retry line, no delivered line.
    @Test func firstTrySuccessDeliversInOrderAndLogsNothing() async throws {
        let forwarder = FakeForwarder()
        let (sender, logger) = make(forwarder)
        defer { sender.stop(); try? FileManager.default.removeItem(at: logger.fileURL) }

        sender.send(notice("lost"))
        sender.send(notice("restored"))
        #expect(await waitUntil { forwarder.sent.count == 2 })
        #expect(forwarder.sent.map(\.message) == ["lost", "restored"])
        #expect(readLog(logger).isEmpty)
    }

    /// The Wi-Fi-down case: the notice retries until the network returns, FIFO order held, one
    /// "will retry" line per notice however many attempts it takes.
    @Test func aFailingNoticeRetriesUntilDeliveredWithoutBlockingOrder() async throws {
        let forwarder = FakeForwarder()
        forwarder.failuresRemaining = 3
        let (sender, logger) = make(forwarder)
        defer { sender.stop(); try? FileManager.default.removeItem(at: logger.fileURL) }

        sender.send(notice("lost"))
        sender.send(notice("restored"))
        #expect(await waitUntil { forwarder.sent.count == 2 })
        #expect(forwarder.sent.map(\.message) == ["lost", "restored"], "restored must never overtake lost")
        #expect(forwarder.attempts == 5)            // 3 failures + 2 successes

        let log = readLog(logger)
        #expect(log.occurrences(of: "[FSD] Could not deliver connection notice yet (network down?) — will retry.") == 1)
        #expect(log.occurrences(of: "[FSD] Connection notice delivered.") == 1)
    }

    /// stop() abandons the queue: stopping DWMB is a deliberate end of coverage.
    @Test func stopAbandonsUndeliveredNotices() async throws {
        let forwarder = FakeForwarder()
        forwarder.failuresRemaining = .max
        let (sender, logger) = make(forwarder)
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }

        sender.send(notice("lost"))
        #expect(await waitUntil { forwarder.attempts >= 2 })    // firmly inside the retry loop
        sender.stop()
        try await Task.sleep(for: .milliseconds(50))            // let an in-flight attempt land
        let after = forwarder.attempts
        try await Task.sleep(for: .milliseconds(200))           // ~20 nominal retry intervals
        #expect(forwarder.attempts == after)
        #expect(forwarder.sent.isEmpty)
    }

    /// A sender dropped without stop() must not retry forever against the server.
    @Test func theRetryLoopDiesWithTheSender() async throws {
        let forwarder = FakeForwarder()
        forwarder.failuresRemaining = .max
        let logger = DWMBLogger(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("dwmb-notice-\(UUID().uuidString).txt"))
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        var sender: ConnectionNoticeSender? =
            ConnectionNoticeSender(forwarder: forwarder, logger: logger, retryInterval: .milliseconds(10))

        sender?.send(notice("lost"))
        #expect(await waitUntil { forwarder.attempts >= 2 })
        sender = nil
        try await Task.sleep(for: .milliseconds(50))
        let after = forwarder.attempts
        try await Task.sleep(for: .milliseconds(200))
        #expect(forwarder.attempts == after)
    }
}
