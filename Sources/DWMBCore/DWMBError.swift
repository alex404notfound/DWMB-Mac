import Foundation

public enum DWMBError: Error, LocalizedError, Equatable {
    case invalidCallsign
    case configuration(String)
    /// `detail` is logged; the user sees the generic registration message.
    case registrationFailed(detail: String)
    case noAdapter
    case adapterSelectionCancelled
    case api(String)
    case capture(String)
    case unexpected(String)
    /// A Start pressed while one is already in flight or a capture is running. Benign — the guard
    /// exists to absorb a double-click — so it must NOT render as a crash-flavoured "Unexpected error".
    case alreadyRunning
    /// `register` could not get an answer from the server at all (transport error or 5xx) — an
    /// outage, as opposed to `registrationFailed`, which is the server saying no. The controller
    /// starts in backup-only mode on this; the description is only shown when it cannot.
    case serverUnreachable(detail: String)
    /// The server answered a forward with a 4xx: it is up but no longer knows this registration.
    case forwardRejected(status: Int, body: String)
    /// The Discord webhook answered with a 4xx other than 429: deleted or mistyped. Never retried.
    case backupRejected(status: Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .invalidCallsign:
            return "Callsign contains impermissible characters. Please use only letters, numbers, underscores, or hyphens."
        case .configuration(let m), .api(let m), .capture(let m):
            return m
        case .registrationFailed:
            return "Failed to register with the server. Please check your callsign and registration code."
        case .noAdapter:
            return "No suitable network adapter was found. Make sure you have an active network connection and that DWMB has capture access (/dev/bpf), then try Start again."
        case .adapterSelectionCancelled:
            return "Adapter selection was cancelled. The client did not start capturing."
        case .alreadyRunning:
            return "The client is already starting or capturing."
        case .serverUnreachable:
            return "The DWMB server could not be reached, and no backup delivery channel is available. Add a Discord webhook to backup.env (Help → Open Backup Config) or try again later."
        case .forwardRejected(_, let body):
            return "[Message forwarding error] \(body)"
        case .backupRejected(let status, let body):
            return "Discord rejected the backup message (HTTP \(status)): \(body)"
        case .unexpected(let m):
            return "Unexpected error: \(m)"
        }
    }
}
