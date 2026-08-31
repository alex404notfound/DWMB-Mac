import Foundation

/// Captures every request made through a URLSession and returns a canned response.
final class StubURLProtocol: URLProtocol {
    struct Recorded { let method: String; let url: URL; let headers: [String: String]; let body: Data? }
    nonisolated(unsafe) static var recorded: [Recorded] = []
    nonisolated(unsafe) static var responder: ((URLRequest) -> (status: Int, body: Data))?

    static func reset(_ responder: @escaping (URLRequest) -> (status: Int, body: Data)) {
        recorded = []
        self.responder = responder
    }

    static func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubURLProtocol.self]
        return c
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open(); defer { stream.close() }
            var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            return data
        }
        Self.recorded.append(Recorded(method: request.httpMethod ?? "GET", url: request.url!,
                                      headers: request.allHTTPHeaderFields ?? [:], body: body))
        let (status, data) = Self.responder!(request)
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
