import Foundation

public enum ServerEnvironment: String, Sendable {
    case production = "Production"
    case development = "Development"
}

/// Port of `ApiManager.LoadServerAddress` + `ServerConfig`.
public enum ServerConfig {
    public static let productionURL = "https://api.dontwallopmebro.com"
    public static let developmentURL = "https://devapi.dontwallopmebro.com"

    public static func serverURL(
        for environment: ServerEnvironment,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let key = environment == .development ? "ServerUrlDev" : "ServerUrl"
        let envVar = environment == .development ? "DWMB_SERVER_URL_DEV" : "DWMB_SERVER_URL"

        var value = processEnvironment[envVar]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty {
            value = (environment == .development ? developmentURL : productionURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if value.isEmpty {
            throw DWMBError.configuration("The DWMB server URL is not configured (ServerConfig.\(key) is empty). This build was not compiled correctly and no runtime override was provided.")
        }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw DWMBError.configuration("The configured DWMB server URL (ServerConfig.\(key)) is not a valid absolute http(s) URL (found: '\(value)'). This build was not compiled correctly.")
        }
        if scheme == "http" && !isLoopback(host) {
            throw DWMBError.configuration("The configured DWMB server URL (ServerConfig.\(key)) uses an insecure 'http://' URL ('\(value)'). Forwarded messages would travel in cleartext. Use 'https://' (plain http is only permitted for localhost).")
        }
        return url
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        // Check for localhost
        if h == "localhost" {
            return true
        }

        // Check for IPv6 loopback
        if h == "::1" {
            return true
        }

        // Check for IPv4 loopback (127.0.0.0/8) - exactly 4 numeric octets with first being 127
        let octets = h.split(separator: ".").map(String.init)
        if octets.count == 4,
           let firstOctet = Int(octets[0]),
           firstOctet == 127,
           let secondOctet = Int(octets[1]), (0...255).contains(secondOctet),
           let thirdOctet = Int(octets[2]), (0...255).contains(thirdOctet),
           let fourthOctet = Int(octets[3]), (0...255).contains(fourthOctet) {
            return true
        }

        return false
    }
}
