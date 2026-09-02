import Foundation
import Testing
@testable import DWMBCore

extension StubURLProtocolSuites {
@Suite(.serialized) struct DiscordWebhookSenderTests {
    let hook = URL(string: "https://discord.com/api/webhooks/123/secret-token")!
    let ts = Date(timeIntervalSince1970: 1_700_000_000)     // 2023-11-14 22:13:20Z
    var wallop: FSDMessage { FSDMessage(timestamp: ts, sender: "EGLL_TWR", recipient: "BAW123", message: "contact me") }

    func sender(mention: String?) -> DiscordWebhookSender {
        DiscordWebhookSender(webhookURL: hook, mentionUserID: mention, configuration: StubURLProtocol.configuration())
    }

    func json(_ req: StubURLProtocol.Recorded) throws -> [String: Any] {
        let body = try #require(req.body)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test func postsTheWebhookPayloadWithAMention() async throws {
        StubURLProtocol.reset { _ in (204, Data()) }
        try await sender(mention: "42").forward(wallop)
        let req = try #require(StubURLProtocol.recorded.first)
        #expect(req.method == "POST")
        #expect(req.url == hook)
        #expect(req.headers["Content-Type"] == "application/json")
        #expect(req.headers["User-Agent"] == "DWMBClient/1.2.2.0")
        let body = try json(req)
        #expect(body["content"] as? String == "<@42> **EGLL_TWR** → BAW123 at 2023-11-14 22:13:20Z: contact me")
        #expect(body["username"] as? String == "DWMB Backup")
        let mentions = try #require(body["allowed_mentions"] as? [String: Any])
        #expect((mentions["parse"] as? [String]) == [])
        #expect((mentions["users"] as? [String]) == ["42"])
    }

    /// No ID configured: no mention prefix, and no `users` key — `allowed_mentions.parse: []`
    /// alone is what stops a wallop's own text from pinging @everyone.
    @Test func omitsTheMentionWithoutAUserID() async throws {
        StubURLProtocol.reset { _ in (200, Data()) }
        try await sender(mention: nil).forward(wallop)
        let body = try json(try #require(StubURLProtocol.recorded.first))
        #expect(body["content"] as? String == "**EGLL_TWR** → BAW123 at 2023-11-14 22:13:20Z: contact me")
        let mentions = try #require(body["allowed_mentions"] as? [String: Any])
        #expect((mentions["parse"] as? [String]) == [])
        #expect(mentions["users"] == nil)
    }

    @Test func contentIsCappedAtDiscordsLimit() {
        let long = FSDMessage(timestamp: ts, sender: "A", recipient: "B", message: String(repeating: "x", count: 2500))
        let content = DiscordWebhookSender.content(for: long, mentionUserID: nil)
        #expect(content.count == DiscordWebhookSender.contentLimit)
        #expect(content.hasSuffix("…"))
        #expect(DiscordWebhookSender.content(for: wallop, mentionUserID: "7").hasPrefix("<@7> "))
    }

    @Test func transient5xxAnd429AreRetryableApiErrors() async {
        StubURLProtocol.reset { _ in (502, Data("bad gateway".utf8)) }
        await #expect(throws: DWMBError.api("[Backup delivery error] HTTP 502: bad gateway")) {
            try await sender(mention: nil).forward(wallop)
        }
        StubURLProtocol.reset { _ in (429, Data("{\"retry_after\":1}".utf8)) }
        await #expect(throws: DWMBError.api("[Backup delivery error] HTTP 429: {\"retry_after\":1}")) {
            try await sender(mention: nil).forward(wallop)
        }
    }

    /// A deleted or mistyped webhook must not be retried every 30 s for the rest of the session.
    @Test func other4xxIsAPermanentRejection() async {
        StubURLProtocol.reset { _ in (404, Data("{\"message\":\"Unknown Webhook\"}".utf8)) }
        await #expect(throws: DWMBError.backupRejected(status: 404, body: "{\"message\":\"Unknown Webhook\"}")) {
            try await sender(mention: nil).forward(wallop)
        }
    }
}
}
