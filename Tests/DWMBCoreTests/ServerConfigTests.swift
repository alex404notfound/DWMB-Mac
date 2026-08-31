import Foundation
import Testing
@testable import DWMBCore

@Suite struct ServerConfigTests {
    @Test func defaultsPerEnvironment() throws {
        #expect(try ServerConfig.serverURL(for: .production, processEnvironment: [:]).absoluteString == "https://api.dontwallopmebro.com")
        #expect(try ServerConfig.serverURL(for: .development, processEnvironment: [:]).absoluteString == "https://devapi.dontwallopmebro.com")
    }

    @Test func environmentVariablesOverride() throws {
        let env = ["DWMB_SERVER_URL": " https://example.test ", "DWMB_SERVER_URL_DEV": "http://localhost:8080"]
        #expect(try ServerConfig.serverURL(for: .production, processEnvironment: env).absoluteString == "https://example.test")
        #expect(try ServerConfig.serverURL(for: .development, processEnvironment: env).absoluteString == "http://localhost:8080")
    }

    @Test func rejectsNonHttpUrls() {
        #expect(throws: DWMBError.configuration("The configured DWMB server URL (ServerConfig.ServerUrl) is not a valid absolute http(s) URL (found: 'ftp://x'). This build was not compiled correctly.")) {
            try ServerConfig.serverURL(for: .production, processEnvironment: ["DWMB_SERVER_URL": "ftp://x"])
        }
        #expect(throws: DWMBError.self) {
            try ServerConfig.serverURL(for: .development, processEnvironment: ["DWMB_SERVER_URL_DEV": "not a url"])
        }
    }

    @Test func rejectsPlainHttpExceptLoopback() throws {
        #expect(throws: DWMBError.configuration("The configured DWMB server URL (ServerConfig.ServerUrlDev) uses an insecure 'http://' URL ('http://example.test'). Forwarded messages would travel in cleartext. Use 'https://' (plain http is only permitted for localhost).")) {
            try ServerConfig.serverURL(for: .development, processEnvironment: ["DWMB_SERVER_URL_DEV": "http://example.test"])
        }
        #expect(try ServerConfig.serverURL(for: .production, processEnvironment: ["DWMB_SERVER_URL": "http://127.0.0.1:9000"]).port == 9000)
        #expect(try ServerConfig.serverURL(for: .production, processEnvironment: ["DWMB_SERVER_URL": "http://[::1]:9000"]).host?.contains("::1") == true)
    }

    @Test func loopbackValidationSecurity() throws {
        // Reject false loopback hosts that merely start with "127."
        #expect(throws: DWMBError.configuration("The configured DWMB server URL (ServerConfig.ServerUrl) uses an insecure 'http://' URL ('http://127.evil-server.com'). Forwarded messages would travel in cleartext. Use 'https://' (plain http is only permitted for localhost).")) {
            try ServerConfig.serverURL(for: .production, processEnvironment: ["DWMB_SERVER_URL": "http://127.evil-server.com"])
        }
        // Accept valid 127.x.x.x IPv4 literals
        #expect(try ServerConfig.serverURL(for: .production, processEnvironment: ["DWMB_SERVER_URL": "http://127.1.2.3:9000"]).port == 9000)
        // Accept localhost in any case
        #expect(try ServerConfig.serverURL(for: .development, processEnvironment: ["DWMB_SERVER_URL_DEV": "http://LOCALHOST"]).host == "LOCALHOST")
    }
}
