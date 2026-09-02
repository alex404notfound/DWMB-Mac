import Foundation

/// The user's backup-delivery settings, read from `backup.env` beside the log file on every Start.
///
/// A file rather than the process environment because a GUI app launched from Finder has no shell
/// environment; the environment still overrides the file so `swift run` development works the way
/// `DWMB_SERVER_URL` already does. The webhook URL is a credential (anyone holding it can post),
/// so nothing here — and nothing that receives this struct — may log it.
public struct BackupConfig: Equatable, Sendable {
    public static let webhookKey = "DWMB_DISCORD_WEBHOOK_URL"
    public static let userIDKey = "DWMB_DISCORD_USER_ID"

    /// Derived from the log path so the two files can never drift into different folders.
    public static let defaultFileURL: URL = DWMBLogger.defaultLogPath
        .deletingLastPathComponent()
        .appendingPathComponent("backup.env")

    /// Every line commented out, so the file parses as empty until the user edits it.
    public static let template = """
    # DWMB backup delivery — used when the DWMB server is unreachable.
    # Discord: Edit Channel → Integrations → Webhooks → New Webhook → Copy Webhook URL
    #DWMB_DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/...
    # Your Discord user ID (Settings → Advanced → Developer Mode, then right-click
    # yourself → Copy User ID). Optional; makes the backup message @mention you.
    #DWMB_DISCORD_USER_ID=123456789012345678

    """

    public var webhookURL: URL?
    public var discordUserID: String?
    /// A malformed value, in user-facing words. The field it describes is left nil so Start can
    /// continue without that channel instead of refusing to run.
    public var problem: String?

    public init(webhookURL: URL? = nil, discordUserID: String? = nil, problem: String? = nil) {
        self.webhookURL = webhookURL
        self.discordUserID = discordUserID
        self.problem = problem
    }

    /// `KEY=VALUE` per line. Blank lines and `#` comments are skipped; the split is at the first
    /// `=`; key and value are trimmed; one pair of matching quotes is stripped; later duplicates
    /// win. No escapes, no `${...}` interpolation, no `export` prefix — this is a settings file,
    /// not a shell script.
    public static func parse(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            values[key] = value
        }
        return values
    }

    /// The environment wins over the file when its trimmed value is non-empty — the same rule
    /// `ServerConfig.serverURL` applies to `DWMB_SERVER_URL`.
    public static func resolve(file: [String: String], processEnvironment: [String: String],
                               commentedOut: [String] = []) -> BackupConfig {
        func pick(_ key: String) -> String? {
            let env = processEnvironment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !env.isEmpty { return env }
            let fromFile = file[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return fromFile.isEmpty ? nil : fromFile
        }
        var config = BackupConfig()
        var problems: [String] = []
        if let raw = pick(webhookKey) {
            if let url = URL(string: raw), url.scheme?.lowercased() == "https",
               let host = url.host, !host.isEmpty {
                config.webhookURL = url
            } else {
                problems.append("\(webhookKey) must be an absolute https:// URL")
            }
        }
        if let raw = pick(userIDKey) {
            if raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
                config.discordUserID = raw
            } else {
                problems.append("\(userIDKey) must contain only digits")
            }
        }
        let stillCommented = commentedOut.filter { pick($0) == nil }
        if !stillCommented.isEmpty {
            let verb = stillCommented.count == 1 ? "is" : "are"
            problems.append("\(stillCommented.joined(separator: " and ")) \(verb) commented out — remove the leading '#'")
        }
        if !problems.isEmpty { config.problem = problems.joined(separator: "; ") }
        return config
    }

    /// Known keys that appear only as `#KEY=value` with a value other than the template's
    /// placeholder — the classic "filled it in but left the '#'" mistake, which would otherwise
    /// read as "no webhook configured" and send the user hunting in the wrong place.
    public static func commentedOutKeys(_ text: String) -> [String] {
        let placeholders = commentedAssignments(template)
        let found = commentedAssignments(text)
        return [webhookKey, userIDKey].filter { key in
            guard let value = found[key], !value.isEmpty else { return false }
            return value != placeholders[key]
        }
    }

    /// `parse` applied to the comment lines only: the text after `#`, when it is itself `KEY=VALUE`.
    private static func commentedAssignments(_ text: String) -> [String: String] {
        let uncommented = text
            .split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("#") }
            .map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        return parse(uncommented)
    }

    /// A missing or unreadable file is an empty file: no channel configured, no problem reported.
    public static func load(fileURL: URL = defaultFileURL,
                            processEnvironment: [String: String] = ProcessInfo.processInfo.environment) -> BackupConfig {
        let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        return resolve(file: parse(text), processEnvironment: processEnvironment,
                       commentedOut: commentedOutKeys(text))
    }

    /// Creates the commented template, owner-readable only, when no file exists. True if it wrote one.
    @discardableResult
    public static func writeTemplateIfMissing(at fileURL: URL = defaultFileURL) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: fileURL.path) else { return false }
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return fm.createFile(atPath: fileURL.path, contents: Data(template.utf8),
                             attributes: [.posixPermissions: 0o600])
    }

    /// True when the file exists and group or others can read it. The app warns; it does not chmod.
    public static func isWorldReadable(_ fileURL: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let mode = attrs[.posixPermissions] as? Int else { return false }
        return mode & 0o044 != 0
    }
}
