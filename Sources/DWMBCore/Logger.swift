import Foundation

/// Append-only log file. Format mirrors the Windows client: `yyyy-MM-dd HH:mm:ssZ: message` (UTC).
public final class DWMBLogger: @unchecked Sendable {
    public static let defaultLogPath: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DontWallopMeBro", isDirectory: true)
        .appendingPathComponent("log.txt")

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
        return f
    }()

    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL = DWMBLogger.defaultLogPath) {
        self.fileURL = fileURL
    }

    /// The Windows client renders every user-visible timestamp with C#'s `"u"` specifier
    /// (`yyyy-MM-dd HH:mm:ssZ`, UTC): the log lines written below, and the forward-failure tooltip
    /// in `MainWindow.UpdateForwardStatus` (`$"Last failure {dateTime:u}: {arg}"`). Exposed so the
    /// UI can render that tooltip through this one formatter instead of keeping a second copy of
    /// the format string that could drift away from the log's.
    public static func timestamp(_ date: Date) -> String { formatter.string(from: date) }

    public func log(_ message: String) {
        let line = "\(Self.timestamp(Date())): \(message)\n"
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: fileURL.path), let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: fileURL)
        }
    }
}
