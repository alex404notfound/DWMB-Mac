import Foundation

/// A FIFO queue that retries `forward` until each item is delivered. Two users: the VATSIM
/// lost/restored notices, and wallops going to the Discord webhook while the server is down.
/// In both the primary use case is a dead network — the item cannot leave the machine until
/// connectivity returns, at which point the queue lands in order, timestamps intact.
///
/// One instance per capture session. A single consumer task drains the stream, so a "restored"
/// can never overtake the "lost" it answers. Items bypass `MessageDeduplicator` and never touch
/// `ForwardStatus`.
public final class RetryingSender: @unchecked Sendable {
    private let continuation: AsyncStream<FSDMessage>.Continuation
    /// Never captures `self` (only the forwarder/logger/interval/strings), so dropping the sender
    /// runs `deinit` even while a delivery is mid-retry; `deinit`'s cancel then ends the loop.
    /// Contrast MessagePipeline, whose consumer may hold `self` because `process()` always
    /// terminates — `deliver` does not until it succeeds or is told the failure is permanent.
    private var consumer: Task<Void, Never>?

    public init(forwarder: MessageForwarder, logger: DWMBLogger,
                retryInterval: Duration = .seconds(30),
                logTag: String = "FSD", itemName: String = "connection notice") {
        let (stream, cont) = AsyncStream.makeStream(of: FSDMessage.self, bufferingPolicy: .unbounded)
        self.continuation = cont
        self.consumer = Task {
            for await item in stream {
                await Self.deliver(item, via: forwarder, logger: logger, retryInterval: retryInterval,
                                   logTag: logTag, itemName: itemName)
                if Task.isCancelled { return }
            }
        }
    }

    deinit { stop() }

    public func send(_ item: FSDMessage) {
        continuation.yield(item)
    }

    /// Abandons undelivered items: the session ended deliberately, so the coverage gap they
    /// describe ended with it.
    public func stop() {
        continuation.finish()
        consumer?.cancel()
    }

    private static func deliver(_ item: FSDMessage, via forwarder: MessageForwarder,
                                logger: DWMBLogger, retryInterval: Duration,
                                logTag: String, itemName: String) async {
        var failedOnce = false
        while !Task.isCancelled {
            do {
                try await forwarder.forward(item)
                if failedOnce { logger.log("[\(logTag)] \(itemName.prefix(1).uppercased() + String(itemName.dropFirst())) delivered.") }
                return
            } catch let DWMBError.backupRejected(status, _) {
                // Only the webhook sender throws this, and only for a 4xx that will not change:
                // a deleted or mistyped webhook. Retrying it forever would be a log-spamming loop.
                if Task.isCancelled { return }
                logger.log("[\(logTag)] Discord rejected the message (HTTP \(status)) — dropped. Check backup.env (Help → Open Backup Config).")
                return
            } catch {
                // A cancelled URLSession call also lands here; stopping must not log "will retry"
                // for a retry that will never happen.
                if Task.isCancelled { return }
                if !failedOnce {
                    failedOnce = true
                    logger.log("[\(logTag)] Could not deliver \(itemName) yet (network down?) — will retry.")
                }
                // try? on purpose: when stop() cancels us mid-sleep this throws, and the while
                // condition then exits the loop.
                try? await Task.sleep(for: retryInterval)
            }
        }
    }
}
