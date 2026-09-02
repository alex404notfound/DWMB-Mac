import Foundation

public struct RegistrationResponse: Decodable, Equatable, Sendable {
    public let token: String
    public let callsign: String
    public let discordId: Int64
    public let discordName: String?

    enum CodingKeys: String, CodingKey {
        case token, callsign
        case discordId = "discord_id"
        case discordName = "discord_name"
    }

    public init(token: String, callsign: String, discordId: Int64, discordName: String?) {
        self.token = token; self.callsign = callsign; self.discordId = discordId; self.discordName = discordName
    }
}

public enum HeartbeatResult: Equatable, Sendable {
    case ok
    case rejected(status: Int)
    case unreachable(String)
}

public protocol DWMBAPI: Sendable {
    var serverURL: URL { get }
    func register(token: String, callsign: String) async throws -> RegistrationResponse
    func forward(_ message: FSDMessage, token: String) async throws
    func heartbeat(token: String) async -> HeartbeatResult
    func deregister(token: String) async throws -> Bool
    func testConnection() async -> Bool
}

/// Port of `ApiManager` (RestSharp) on top of URLSession.
public final class DWMBAPIClient: DWMBAPI {
    public static let clientVersion = "DWMBClient/\(AppInfo.displayVersion)"

    static let registrationPath = "/api/v1/register"
    static let messagingPath = "/api/v1/messaging"
    static let deregistrationPath = "/api/v1/deregister"
    static let testPath = "/api/v1/test"
    static let heartbeatPath = "/api/v1/heartbeat"

    public let serverURL: URL
    private let session: URLSession

    public init(serverURL: URL, configuration: URLSessionConfiguration = .ephemeral) {
        self.serverURL = serverURL
        configuration.httpAdditionalHeaders = ["User-Agent": Self.clientVersion]
        self.session = URLSession(configuration: configuration)
    }

    // MARK: Endpoints

    public func register(token: String, callsign: String) async throws -> RegistrationResponse {
        let req = request(path: Self.registrationPath, method: "GET",
                          query: [URLQueryItem(name: "token", value: token), URLQueryItem(name: "callsign", value: callsign)])
        let target = endpointURL(path: Self.registrationPath).absoluteString
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await perform(req)
        } catch {
            throw DWMBError.serverUnreachable(detail: "Target=\(target); HTTP=0; ErrorMessage=\(error.localizedDescription); ResponseSnippet=")
        }
        let snippet = Self.snippet(data)
        let statusText = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        let detail = "Target=\(target); HTTP=\(response.statusCode) \(statusText); ErrorMessage=; ResponseSnippet=\(snippet)"
        if response.statusCode >= 500 { throw DWMBError.serverUnreachable(detail: detail) }
        guard (200..<300).contains(response.statusCode),
              let decoded = try? JSONDecoder().decode(RegistrationResponse.self, from: data) else {
            throw DWMBError.registrationFailed(detail: detail)
        }
        if decoded.discordId == 0 {
            throw DWMBError.registrationFailed(detail: "Registration succeeded but DiscordId was 0 (Discord user not found/linked).")
        }
        return decoded
    }

    public func forward(_ message: FSDMessage, token: String) async throws {
        struct Payload: Encodable { let token: String; let messages: [Item] }
        struct Item: Encodable { let timestamp: String; let sender: String; let receiver: String; let message: String }
        let millis = Int64((message.timestamp.timeIntervalSince1970 * 1000).rounded(.down))
        let body = Payload(token: token, messages: [Item(timestamp: String(millis), sender: message.sender,
                                                          receiver: message.recipient, message: message.message)])
        var req = request(path: Self.messagingPath, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await perform(req) }
        catch { throw DWMBError.api("[Message forwarding error] \(error.localizedDescription)") }
        guard (200..<300).contains(response.statusCode) else {
            let body = String(decoding: data, as: UTF8.self)
            if Self.isRejection(response.statusCode) {
                throw DWMBError.forwardRejected(status: response.statusCode, body: body)
            }
            throw DWMBError.api("[Message forwarding error] \(body)")
        }
    }

    public func heartbeat(token: String) async -> HeartbeatResult {
        let req = request(path: Self.heartbeatPath, method: "GET", query: [URLQueryItem(name: "token", value: token)])
        let response: HTTPURLResponse
        do { (_, response) = try await perform(req) }
        catch { return .unreachable(error.localizedDescription) }
        if (200..<300).contains(response.statusCode) { return .ok }
        if Self.isRejection(response.statusCode) { return .rejected(status: response.statusCode) }
        return .unreachable("HTTP \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))")
    }

    public func deregister(token: String) async throws -> Bool {
        let req = request(path: Self.deregistrationPath + "/" + token, method: "DELETE")
        let (data, _) = try await perform(req)
        let body = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.caseInsensitiveCompare("ok") == .orderedSame
    }

    public func testConnection() async -> Bool {
        await succeeds(request(path: Self.testPath, method: "GET"))
    }

    // MARK: Helpers

    /// The one rule every endpoint uses: a 4xx other than 429 is the server saying no; anything
    /// else that is not a success is the server (or the path to it) being unavailable.
    static func isRejection(_ status: Int) -> Bool { (400..<500).contains(status) && status != 429 }

    /// Joins `serverURL` and `path` the one way both the real requests and the
    /// error-detail `Target=` strings are built, so the two can never disagree.
    private func endpointURL(path: String) -> URL {
        var comps = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        comps.path = (comps.path == "/" ? "" : comps.path) + path
        comps.queryItems = nil
        return comps.url!
    }

    private func request(path: String, method: String, query: [URLQueryItem] = []) -> URLRequest {
        var comps = URLComponents(url: endpointURL(path: path), resolvingAgainstBaseURL: false)!
        comps.queryItems = query.isEmpty ? nil : query
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = 30
        return req
    }

    private func perform(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    private func succeeds(_ req: URLRequest) async -> Bool {
        guard let (_, resp) = try? await perform(req) else { return false }
        return (200..<300).contains(resp.statusCode)
    }

    /// Windows client truncates the response body to 300 chars for the error detail.
    static func snippet(_ data: Data) -> String {
        let s = String(decoding: data, as: UTF8.self)
        return s.count > 300 ? String(s.prefix(300)) + "..." : s
    }
}
