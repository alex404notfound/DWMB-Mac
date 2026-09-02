import Foundation

/// Posts messages to one Discord webhook. A `MessageForwarder`, so the backup path and the retry
/// queue treat it exactly like the server path — and so the VATSIM notices and server alerts,
/// which are `FSDMessage`s from sender `DWMB`, render through it unchanged.
///
/// Never logs: the webhook URL is a credential, and the safest way to keep it out of log.txt is
/// for the one type that holds it to write nothing at all.
public final class DiscordWebhookSender: MessageForwarder, @unchecked Sendable {
    public static let contentLimit = 2000
    public static let username = "DWMB Backup"

    private let webhookURL: URL
    private let mentionUserID: String?
    private let session: URLSession

    public init(webhookURL: URL, mentionUserID: String?, configuration: URLSessionConfiguration = .ephemeral) {
        self.webhookURL = webhookURL
        self.mentionUserID = mentionUserID
        configuration.httpAdditionalHeaders = ["User-Agent": DWMBAPIClient.clientVersion]
        self.session = URLSession(configuration: configuration)
    }

    /// `<@id> **SENDER** → RECIPIENT at <ts>: text`, cut to Discord's limit with a visible `…`.
    public static func content(for message: FSDMessage, mentionUserID: String?) -> String {
        let mention = mentionUserID.map { "<@\($0)> " } ?? ""
        let full = "\(mention)**\(message.sender)** → \(message.recipient) at \(DWMBLogger.timestamp(message.timestamp)): \(message.message)"
        guard full.count > contentLimit else { return full }
        return String(full.prefix(contentLimit - 1)) + "…"
    }

    public func forward(_ message: FSDMessage) async throws {
        // `allowed_mentions.parse: []` means nothing in the text itself can ping anyone; only the
        // explicitly listed user is. Synthesized Encodable omits a nil `users`.
        struct AllowedMentions: Encodable { let parse: [String]; let users: [String]? }
        struct Payload: Encodable { let content: String; let username: String; let allowed_mentions: AllowedMentions }
        let payload = Payload(content: Self.content(for: message, mentionUserID: mentionUserID),
                              username: Self.username,
                              allowed_mentions: AllowedMentions(parse: [], users: mentionUserID.map { [$0] }))
        var req = URLRequest(url: webhookURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)

        let data: Data
        let response: HTTPURLResponse
        do {
            let (d, r) = try await session.data(for: req)
            guard let http = r as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            (data, response) = (d, http)
        } catch {
            throw DWMBError.api("[Backup delivery error] \(error.localizedDescription)")
        }
        if (200..<300).contains(response.statusCode) { return }
        let body = DWMBAPIClient.snippet(data)
        if DWMBAPIClient.isRejection(response.statusCode) {
            throw DWMBError.backupRejected(status: response.statusCode, body: body)
        }
        throw DWMBError.api("[Backup delivery error] HTTP \(response.statusCode): \(body)")
    }
}
