import Foundation
import Testing
@testable import DWMBCore

extension StubURLProtocolSuites {
@Suite(.serialized) struct DWMBAPIClientTests {
    let base = URL(string: "https://api.example.test")!
    func client() -> DWMBAPIClient { DWMBAPIClient(serverURL: base, configuration: StubURLProtocol.configuration()) }

    @Test func registerSendsQueryParamsAndUserAgentAndDecodesResponse() async throws {
        StubURLProtocol.reset { _ in (200, Data(#"{"token":"srv-token","callsign":"BAW123","discord_id":42,"discord_name":"pilot"}"#.utf8)) }
        let r = try await client().register(token: "abc", callsign: "BAW123")
        #expect(r == RegistrationResponse(token: "srv-token", callsign: "BAW123", discordId: 42, discordName: "pilot"))
        let req = try #require(StubURLProtocol.recorded.first)
        #expect(req.method == "GET")
        #expect(req.url.absoluteString == "https://api.example.test/api/v1/register?token=abc&callsign=BAW123")
        #expect(req.headers["User-Agent"] == "DWMBClient/1.2.2.0")
    }

    @Test func registerFailsWithDetailOnHttpError() async {
        StubURLProtocol.reset { _ in (401, Data("bad code".utf8)) }
        await #expect(throws: DWMBError.registrationFailed(detail: "Target=https://api.example.test/api/v1/register; HTTP=401 unauthorized; ErrorMessage=; ResponseSnippet=bad code")) {
            try await client().register(token: "abc", callsign: "BAW123")
        }
    }

    @Test func registerBuildsTargetFromSameJoinAsRequestURLWithTrailingSlashBase() async throws {
        let trailingSlashBase = URL(string: "https://api.example.test/")!
        let trailingSlashClient = DWMBAPIClient(serverURL: trailingSlashBase, configuration: StubURLProtocol.configuration())
        StubURLProtocol.reset { _ in (401, Data("x".utf8)) }
        do {
            _ = try await trailingSlashClient.register(token: "abc", callsign: "BAW123")
            Issue.record("expected throw")
        } catch let DWMBError.registrationFailed(detail) {
            #expect(detail.hasPrefix("Target=https://api.example.test/api/v1/register;"))
        }
        let req = try #require(StubURLProtocol.recorded.first)
        #expect(req.url.absoluteString == "https://api.example.test/api/v1/register?token=abc&callsign=BAW123")
    }

    @Test func registerFailsWhenDiscordIdIsZero() async {
        StubURLProtocol.reset { _ in (200, Data(#"{"token":"t","callsign":"BAW123","discord_id":0,"discord_name":null}"#.utf8)) }
        await #expect(throws: DWMBError.registrationFailed(detail: "Registration succeeded but DiscordId was 0 (Discord user not found/linked).")) {
            try await client().register(token: "abc", callsign: "BAW123")
        }
    }

    @Test func registerFailsWithDetailOnUndecodableBody() async throws {
        StubURLProtocol.reset { _ in (200, Data("<html>".utf8)) }
        do {
            _ = try await client().register(token: "abc", callsign: "BAW123")
            Issue.record("expected throw")
        } catch let DWMBError.registrationFailed(detail) {
            #expect(detail.hasPrefix("Target=https://api.example.test/api/v1/register; HTTP=200"))
            #expect(detail.hasSuffix("ResponseSnippet=<html>"))
        }
    }

    @Test func forwardPostsJsonBody() async throws {
        StubURLProtocol.reset { _ in (200, Data("ok".utf8)) }
        let ts = Date(timeIntervalSince1970: 1_700_000_000.5)
        let m = FSDMessage(timestamp: ts, sender: "EGLL_TWR", recipient: "BAW123", message: "contact me")
        try await client().forward(m, token: "srv-token")
        let req = try #require(StubURLProtocol.recorded.first)
        #expect(req.method == "POST")
        #expect(req.url.path == "/api/v1/messaging")
        #expect(req.headers["Content-Type"] == "application/json")
        let body = try #require(req.body)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["token"] as? String == "srv-token")
        let msgs = try #require(json["messages"] as? [[String: Any]])
        #expect(msgs.count == 1)
        #expect(msgs[0]["timestamp"] as? String == "1700000000500")
        #expect(msgs[0]["sender"] as? String == "EGLL_TWR")
        #expect(msgs[0]["receiver"] as? String == "BAW123")
        #expect(msgs[0]["message"] as? String == "contact me")
    }

    @Test func forwardThrowsApiErrorWithBodyOnFailure() async {
        StubURLProtocol.reset { _ in (500, Data("boom".utf8)) }
        let m = FSDMessage(timestamp: Date(), sender: "A", recipient: "B", message: "c")
        await #expect(throws: DWMBError.api("[Message forwarding error] boom")) {
            try await client().forward(m, token: "t")
        }
    }

    @Test func heartbeatAndTestReportSuccess() async throws {
        StubURLProtocol.reset { req in (req.url!.path.hasSuffix("/test") ? 200 : 503, Data()) }
        #expect(await client().testConnection() == true)
        #expect(await client().heartbeat(token: "srv-token") == .unreachable("HTTP 503 service unavailable"))
        let hb = try #require(StubURLProtocol.recorded.last)
        #expect(hb.url.absoluteString == "https://api.example.test/api/v1/heartbeat?token=srv-token")
    }

    @Test func heartbeatClassifiesOkRejectedAndUnreachable() async {
        StubURLProtocol.reset { _ in (200, Data()) }
        #expect(await client().heartbeat(token: "t") == .ok)
        StubURLProtocol.reset { _ in (401, Data("expired".utf8)) }
        #expect(await client().heartbeat(token: "t") == .rejected(status: 401))
        StubURLProtocol.reset { _ in (429, Data()) }
        #expect(await client().heartbeat(token: "t") == .unreachable("HTTP 429 \(HTTPURLResponse.localizedString(forStatusCode: 429))"))   // Foundation says "client error" for 429; do not hard-code it
    }

    /// A dead server (or a proxy in front of one) is an outage, not a bad code.
    @Test func registerThrowsServerUnreachableOn5xx() async {
        StubURLProtocol.reset { _ in (503, Data("down".utf8)) }
        await #expect(throws: DWMBError.serverUnreachable(detail: "Target=https://api.example.test/api/v1/register; HTTP=503 service unavailable; ErrorMessage=; ResponseSnippet=down")) {
            try await client().register(token: "abc", callsign: "BAW123")
        }
    }

    @Test func forwardThrowsForwardRejectedOn4xxButNotOn429() async {
        let m = FSDMessage(timestamp: Date(), sender: "A", recipient: "B", message: "c")
        StubURLProtocol.reset { _ in (403, Data("unknown token".utf8)) }
        await #expect(throws: DWMBError.forwardRejected(status: 403, body: "unknown token")) {
            try await client().forward(m, token: "t")
        }
        StubURLProtocol.reset { _ in (429, Data("slow down".utf8)) }
        await #expect(throws: DWMBError.api("[Message forwarding error] slow down")) {
            try await client().forward(m, token: "t")
        }
    }

    @Test func deregisterUsesDeleteAndChecksOkBody() async throws {
        StubURLProtocol.reset { _ in (200, Data("OK".utf8)) }
        #expect(try await client().deregister(token: "abc") == true)
        let req = try #require(StubURLProtocol.recorded.first)
        #expect(req.method == "DELETE")
        #expect(req.url.absoluteString == "https://api.example.test/api/v1/deregister/abc")
        StubURLProtocol.reset { _ in (200, Data("nope".utf8)) }
        #expect(try await client().deregister(token: "abc") == false)
    }
}
}
