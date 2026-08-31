import Foundation
import Testing
@testable import DWMBCore

actor RecordingForwarder: MessageForwarder {
    var forwarded: [FSDMessage] = []
    var failWith: DWMBError?
    func setFailure(_ e: DWMBError?) { failWith = e }
    func forward(_ message: FSDMessage) async throws {
        if let failWith { throw failWith }
        forwarded.append(message)
    }
}

final class StatusSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [ForwardStatus] = []
    var values: [ForwardStatus] { lock.lock(); defer { lock.unlock() }; return _values }
    func append(_ s: ForwardStatus) { lock.lock(); _values.append(s); lock.unlock() }
}

/// Lets a status callback reach the pipeline that owns it. The reference is weak because the
/// pipeline retains the callback, so a strong one would close a retain cycle.
final class PipelineRef: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _pipeline: MessagePipeline?
    var pipeline: MessagePipeline? {
        get { lock.lock(); defer { lock.unlock() }; return _pipeline }
        set { lock.lock(); _pipeline = newValue; lock.unlock() }
    }
}

/// One-way flag, for observing an event raised on another task.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isSet = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return _isSet }
    func set() { lock.lock(); _isSet = true; lock.unlock() }
}

@Suite struct MessagePipelineTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    /// Callers must delete `fileURL` when done — see the `defer` in each test.
    func tempLogger() -> DWMBLogger {
        DWMBLogger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-pipe-\(UUID().uuidString).txt"))
    }

    @Test func forwardsOnlyAddressedMessagesAndDedupes() async throws {
        let fwd = RecordingForwarder()
        let sink = StatusSink()
        let logger = tempLogger()
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        let p = MessagePipeline(callsign: "BAW123", forwarder: fwd, logger: logger) { sink.append($0) }
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:contact me\r\n$CRSERVER:BAW123:ATC\r\n".utf8), timestamp: t0)
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:contact me\r\n".utf8), timestamp: t0.addingTimeInterval(1))   // duplicate
        p.ingest(payload: Array("#TMEGLL_TWR:DLH1:contact me\r\n#TMEGLL_APP:*:BAW123, descend\r\n".utf8), timestamp: t0.addingTimeInterval(3))
        await p.finish()
        let got = await fwd.forwarded
        #expect(got.map(\.message) == ["contact me", "BAW123, descend"])
        #expect(p.status == ForwardStatus())
        // The dedupe log string is spec-mandated verbatim, double space included.
        let log = try String(contentsOf: logger.fileURL, encoding: .utf8)
        #expect(log.contains("Duplicate message detected within 2 seconds.  Ignoring."))
    }

    @Test func recordsFailuresAndNotifies() async throws {
        let fwd = RecordingForwarder()
        await fwd.setFailure(.api("[Message forwarding error] boom"))
        let sink = StatusSink()
        let readBack = StatusSink()
        let ref = PipelineRef()
        let logger = tempLogger()
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        // The callback reads `p.status`, which takes the same non-recursive NSLock that
        // `recordFailure` holds while mutating `_status`. This pins the notification to OUTSIDE
        // the lock: if `onStatusChanged(snapshot)` were moved above `lock.unlock()`, this test
        // would HANG on a deadlocked consumer task rather than report a failed expectation.
        let p = MessagePipeline(callsign: "BAW123", forwarder: fwd, logger: logger) { s in
            sink.append(s)
            if let live = ref.pipeline?.status { readBack.append(live) }
        }
        ref.pipeline = p
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:one\r\n".utf8), timestamp: t0)
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:one\r\n".utf8), timestamp: t0.addingTimeInterval(0.5)) // NOT a duplicate: first was never forwarded
        await p.finish()
        #expect(p.status.failures == 2)
        #expect(p.status.lastError == "[Message forwarding error] boom")
        let lastErrorDate = try #require(p.status.lastErrorDate)
        #expect(abs(lastErrorDate.timeIntervalSinceNow) < 60)
        #expect(sink.values.map(\.failures) == [1, 2])
        #expect(readBack.values.map(\.failures) == [1, 2])
        // One contiguous match: t0 renders deterministically, so the whole line is pinned.
        let log = try String(contentsOf: logger.fileURL, encoding: .utf8)
        #expect(log.contains(#"[FORWARD-ERROR] Failed to forward message (EGLL_TWR > BAW123 (2023-11-14 22:13:20Z):"one" ): [Message forwarding error] boom"#))
    }

    @Test func finishIsIdempotentAndIngestAfterFinishIsIgnored() async {
        let fwd = RecordingForwarder()
        let logger = tempLogger()
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        let p = MessagePipeline(callsign: "BAW123", forwarder: fwd, logger: logger) { _ in }
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:early\r\n".utf8), timestamp: t0)   // positive control
        await p.finish()
        #expect(await fwd.forwarded.map(\.message) == ["early"])
        p.ingest(payload: Array("#TMEGLL_TWR:BAW123:late\r\n".utf8), timestamp: t0.addingTimeInterval(10))
        await p.finish()
        #expect(await fwd.forwarded.map(\.message) == ["early"])   // the post-finish payload was dropped
    }

    /// Regression test for the missing `deinit`. Dropping the last `AsyncStream.Continuation`
    /// reference does NOT terminate the stream, so without `deinit { continuation.finish() }` the
    /// consumer task stays suspended in `for await` forever. `[weak self]` does not save this case:
    /// once the pipeline is gone nobody can yield, so the loop is never woken to trip the guard.
    /// The task handle is the only thing that outlives the instance and reports whether the loop
    /// exited, so it is captured before the pipeline is dropped.
    @Test func consumerExitsWhenPipelineIsDeallocatedWithoutFinish() async {
        let logger = tempLogger()
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        var p: MessagePipeline? = MessagePipeline(callsign: "BAW123", forwarder: RecordingForwarder(),
                                                  logger: logger) { _ in }
        let consumer = p!.consumer!
        p = nil                       // drop the pipeline WITHOUT calling finish()

        let exited = Flag()
        // Deliberately not cancelled on the failure path: `Task.value` on a non-throwing
        // `Task<Void, Never>` has no cancellation path, so cancel() would be a no-op that merely
        // reads like cleanup. If the deinit regresses, this watcher stays suspended for the rest of
        // the process -- acceptable, because the run has already failed and the test still returns
        // a failed expectation rather than hanging the suite.
        _ = Task { await consumer.value; exited.set() }
        let deadline = Date().addingTimeInterval(2)
        while !exited.isSet && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(exited.isSet, "consumer task is still suspended in `for await` after the pipeline was deallocated")
    }
}
