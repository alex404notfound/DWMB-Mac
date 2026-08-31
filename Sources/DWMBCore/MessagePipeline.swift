import Foundation

public protocol MessageForwarder: Sendable {
    func forward(_ message: FSDMessage) async throws
}

public struct ForwardStatus: Equatable, Sendable {
    public var failures: Int = 0
    public var lastError: String? = nil
    public var lastErrorDate: Date? = nil
    public init() {}
}

/// Port of `DWMBClient.ProcessIncomingFsdPacket`. Payloads are processed strictly in order
/// by a single consumer task so the dedupe state is never raced.
public final class MessagePipeline: @unchecked Sendable {
    private let callsign: String
    private let forwarder: MessageForwarder
    private let logger: DWMBLogger
    private let onStatusChanged: @Sendable (ForwardStatus) -> Void

    private let continuation: AsyncStream<(Date, [UInt8])>.Continuation
    /// Internal rather than `private` so the dealloc regression test can retain the task handle
    /// past the instance's lifetime; it is the only thing that outlives `deinit` and reports
    /// whether the consumer loop exited. Must stay an implicitly-unwrapped `var`: the `[weak self]`
    /// capture below counts as a use of `self` before initialisation, so it cannot be a `let`.
    /// The setter stays private: reassigning it from elsewhere in the module would orphan the
    /// running task rather than stop it, and `finish()` would then await the wrong handle.
    private(set) var consumer: Task<Void, Never>!
    private var dedup = MessageDeduplicator()          // touched only by the consumer task

    private let lock = NSLock()
    private var _status = ForwardStatus()
    public var status: ForwardStatus { lock.lock(); defer { lock.unlock() }; return _status }

    /// Deliberate, reviewed deviation from the Windows client: .NET's `string.Format` renders `{2}`
    /// with the *current culture's* general date format, so the `[FORWARD-ERROR]` description line
    /// differs from machine to machine there. Reproducing a culture-dependent rendering is not a
    /// fidelity win, so this port uses the stable "u"-style format the spec's Logging section
    /// mandates elsewhere. Accepted.
    private static let tsFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"; return f
    }()

    public init(callsign: String, forwarder: MessageForwarder, logger: DWMBLogger,
                onStatusChanged: @escaping @Sendable (ForwardStatus) -> Void) {
        self.callsign = callsign
        self.forwarder = forwarder
        self.logger = logger
        self.onStatusChanged = onStatusChanged
        // Deliberate, reviewed deviation from the Windows client: there, ProcessIncomingFsdPacket runs
        // synchronously on the SharpPcap callback thread with a blocking RestSharp call, so a hung API
        // stalls capture and excess packets are dropped in libpcap's ring buffer. This port decouples
        // the two with an unbounded queue to keep the pcap callback non-blocking; the trade-off is that
        // during an API outage payloads accumulate in memory instead of being dropped. Accepted.
        let (stream, cont) = AsyncStream.makeStream(of: (Date, [UInt8]).self, bufferingPolicy: .unbounded)
        self.continuation = cont
        self.consumer = Task { [weak self] in
            for await (timestamp, payload) in stream {
                guard let self else { return }
                await self.process(payload: payload, timestamp: timestamp)
            }
        }
    }

    /// Dropping the last `AsyncStream.Continuation` reference does NOT terminate the stream, so a
    /// pipeline deallocated without `await finish()` would leave its consumer suspended in `for await`
    /// forever. The `[weak self]` capture does not save that case: once `self` is gone nobody can
    /// yield, so the loop is never woken to trip the guard. Mirrors `PacketCapture.deinit { stop() }`.
    deinit { continuation.finish() }

    public func ingest(payload: [UInt8], timestamp: Date = Date()) {
        continuation.yield((timestamp, payload))
    }

    /// Stops accepting payloads and waits until everything already queued has been handled.
    public func finish() async {
        continuation.finish()
        await consumer.value
    }

    private func process(payload: [UInt8], timestamp: Date) async {
        for message in FSDLineParser.messages(inPayload: payload, timestamp: timestamp) {
            guard message.shouldForward(forCallsign: callsign) else { continue }
            if dedup.isDuplicate(message) {
                logger.log("Duplicate message detected within 2 seconds.  Ignoring.")
                continue
            }
            do {
                try await forwarder.forward(message)
                dedup.recordForwarded(message)
            } catch {
                let desc = "\(message.sender) > \(message.recipient) (\(Self.tsFormatter.string(from: message.timestamp))):\"\(message.message)\" "
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                logger.log("[FORWARD-ERROR] Failed to forward message (\(desc)): \(text)")
                recordFailure(text)
            }
        }
    }

    private func recordFailure(_ text: String) {
        lock.lock()
        _status.failures += 1
        _status.lastError = text
        _status.lastErrorDate = Date()
        let snapshot = _status
        lock.unlock()
        onStatusChanged(snapshot)
    }
}

/// Adapts `DWMBAPI.forward` to `MessageForwarder` with a fixed token.
public struct APIForwarder: MessageForwarder {
    public let api: DWMBAPI
    public let token: String
    public init(api: DWMBAPI, token: String) { self.api = api; self.token = token }
    public func forward(_ message: FSDMessage) async throws { try await api.forward(message, token: token) }
}
