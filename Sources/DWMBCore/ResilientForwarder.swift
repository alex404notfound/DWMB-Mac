import Foundation

/// What one attempt against the server taught us. `rejected` is a 4xx: the server is up but no
/// longer knows this registration, which the controller treats as "re-register", not "outage".
public enum ServerOutcome: Equatable, Sendable {
    case ok
    case unreachable(String)
    case rejected(status: Int, body: String)
}

/// The one forwarder the pipeline (and the notice queue) sees: server first, backup on failure,
/// backup only while there is no server path. The server path is swappable because it appears
/// late in a backup-only session (registration finally succeeded) and disappears again when the
/// server forgets the registration.
///
/// A backup success returns normally, so `ForwardStatus.failures` counts only wallops that no
/// channel could take. With no backup channel configured the original server error is rethrown
/// untouched, so an unconfigured install behaves byte-for-byte as it did before.
public final class ResilientForwarder: MessageForwarder, @unchecked Sendable {
    private let lock = NSLock()
    private var server: MessageForwarder?
    private let backup: BackupChannels
    private let logger: DWMBLogger
    private let onServerOutcome: @Sendable (ServerOutcome) -> Void

    public init(server: MessageForwarder?, backup: BackupChannels, logger: DWMBLogger,
                onServerOutcome: @escaping @Sendable (ServerOutcome) -> Void) {
        self.server = server
        self.backup = backup
        self.logger = logger
        self.onServerOutcome = onServerOutcome
    }

    public func setServer(_ forwarder: MessageForwarder?) {
        lock.lock(); server = forwarder; lock.unlock()
    }

    private var currentServer: MessageForwarder? {
        lock.lock(); defer { lock.unlock() }; return server
    }

    /// Same shape as the pipeline's `[FORWARD-ERROR]` description, trailing space included.
    static func describe(_ m: FSDMessage) -> String {
        "\(m.sender) > \(m.recipient) (\(DWMBLogger.timestamp(m.timestamp))):\"\(m.message)\" "
    }

    public func forward(_ message: FSDMessage) async throws {
        guard let server = currentServer else {
            logger.log("[BACKUP] Forwarding via backup (not registered): \(Self.describe(message))")
            try await backup.forward(message)
            return
        }
        do {
            try await server.forward(message)
            onServerOutcome(.ok)
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let e = error as? DWMBError, case let .forwardRejected(status, body) = e {
                onServerOutcome(.rejected(status: status, body: body))
            } else {
                onServerOutcome(.unreachable(text))
            }
            guard !backup.isEmpty else { throw error }
            logger.log("[FORWARD-ERROR] Server forward failed (\(Self.describe(message))): \(text) — delivering via backup")
            try await backup.forward(message)
        }
    }
}
