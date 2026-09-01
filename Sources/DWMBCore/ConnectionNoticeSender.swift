import Foundation

/// Delivers connection lost/restored notices through the existing messaging endpoint, retrying
/// until each one gets through. The primary use case is precisely a dead network: the "lost"
/// notice cannot leave the machine until connectivity returns, at which point the queued pair
/// lands together, timestamped with when the gap actually started and ended.
///
/// One instance per capture session. A single consumer task drains a FIFO stream, so a "restored"
/// can never overtake the "lost" it answers. Notices deliberately bypass `MessageDeduplicator`
/// and never touch `ForwardStatus` — the red "Forwarding: N failed" box keeps meaning wallop
/// health, not notice health.
public final class ConnectionNoticeSender: @unchecked Sendable {
    private let continuation: AsyncStream<FSDMessage>.Continuation
    /// Never captures `self` (only the forwarder/logger/interval values), so dropping the sender
    /// runs `deinit` even while a delivery is mid-retry; `deinit`'s cancel then ends the loop.
    /// Contrast MessagePipeline, whose consumer may hold `self` because `process()` always
    /// terminates — `deliver` does not until it succeeds.
    private var consumer: Task<Void, Never>?

    public init(forwarder: MessageForwarder, logger: DWMBLogger,
                retryInterval: Duration = .seconds(30)) {
        let (stream, cont) = AsyncStream.makeStream(of: FSDMessage.self, bufferingPolicy: .unbounded)
        self.continuation = cont
        self.consumer = Task {
            for await notice in stream {
                await Self.deliver(notice, via: forwarder, logger: logger, retryInterval: retryInterval)
                if Task.isCancelled { return }
            }
        }
    }

    deinit { stop() }

    public func send(_ notice: FSDMessage) {
        continuation.yield(notice)
    }

    /// Abandons undelivered notices: the session ended deliberately, so the coverage gap they
    /// describe ended with it.
    public func stop() {
        continuation.finish()
        consumer?.cancel()
    }

    private static func deliver(_ notice: FSDMessage, via forwarder: MessageForwarder,
                                logger: DWMBLogger, retryInterval: Duration) async {
        var failedOnce = false
        while !Task.isCancelled {
            do {
                try await forwarder.forward(notice)
                if failedOnce { logger.log("[FSD] Connection notice delivered.") }
                return
            } catch {
                // A cancelled URLSession call also lands here; stopping must not log "will retry"
                // for a retry that will never happen.
                if Task.isCancelled { return }
                if !failedOnce {
                    failedOnce = true
                    logger.log("[FSD] Could not deliver connection notice yet (network down?) — will retry.")
                }
                // try? on purpose: when stop() cancels us mid-sleep this throws, and the while
                // condition then exits the loop.
                try? await Task.sleep(for: retryInterval)
            }
        }
    }
}
