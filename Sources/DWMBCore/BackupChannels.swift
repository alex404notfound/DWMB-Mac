import Foundation

/// The backup destinations for one capture session, behind the same `MessageForwarder` face as
/// the server path. `ResilientForwarder` hands wallops here; the controller hands alerts here.
///
/// The Mac notifier is called directly (local, instant, never retried — its failures are its own
/// and it logs them). Discord goes through a `RetryingSender`, so a wallop that cannot leave the
/// machine during a network outage lands later with its original timestamp. `discordOneShot` is
/// the raw webhook sender for the server-down/back alerts, which must NOT queue (see the
/// controller's alert rule).
public struct BackupChannels: MessageForwarder, Sendable {
    public let mac: MessageForwarder?
    public let discord: RetryingSender?
    public let discordOneShot: MessageForwarder?

    public static let none = BackupChannels(mac: nil, discord: nil, discordOneShot: nil)

    public init(mac: MessageForwarder?, discord: RetryingSender?, discordOneShot: MessageForwarder?) {
        self.mac = mac
        self.discord = discord
        self.discordOneShot = discordOneShot
    }

    public var isEmpty: Bool { mac == nil && discord == nil }

    /// Throws only when there is nowhere to send: enqueueing on the Discord queue always
    /// succeeds, and the Mac notifier's errors are logged by the notifier itself.
    public func forward(_ message: FSDMessage) async throws {
        guard !isEmpty else { throw DWMBError.api("No backup channel available") }
        if let mac { try? await mac.forward(message) }
        discord?.send(message)
    }

    public func stop() { discord?.stop() }
}
