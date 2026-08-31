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
        case .unexpected(let m):
            return "Unexpected error: \(m)"
        }
    }
}
