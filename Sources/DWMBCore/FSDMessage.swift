import Foundation

public struct FSDMessage: Equatable, Sendable {
    public let timestamp: Date
    public let sender: String
    public let recipient: String
    public let message: String

    public init(timestamp: Date, sender: String, recipient: String, message: String) {
        self.timestamp = timestamp
        self.sender = sender
        self.recipient = recipient
        self.message = message
    }

    /// Port of `DWMBClient.IsForwardMessage`.
    public func shouldForward(forCallsign callsign: String) -> Bool {
        func eq(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        let systemTraffic = eq(sender, "server") || eq(recipient, "server")
            || eq(recipient, "fp") || eq(recipient, "data")
        let addressedInText: Bool = {
            guard message.count > callsign.count,
                  message.lowercased().hasPrefix(callsign.lowercased()) else { return false }
            let next = message[message.index(message.startIndex, offsetBy: callsign.count)]
            return next == " " || next == ","
        }()
        let addressed = addressedInText || eq(recipient, callsign)
        let fromSelf = eq(sender, callsign)
        return !systemTraffic && addressed && !fromSelf
    }
}

public enum FSDLineParser {
    static let markers: Set<Character> = ["$", "#", "%", "@"]

    /// Drops any leading junk before the FSD packet on the line, by cutting once at the earliest
    /// marker.
    ///
    /// **Deliberate divergence — this fixes a bug in the Windows client.** It applies four separate
    /// greedy regexes in sequence (`^.*\$`, `^.*#`, `^.*%`, `^.*@`), each cutting to the *last*
    /// occurrence of its own marker. Two consequences, both verified against the original:
    ///
    /// 1. Any message whose text contains `$`, `#`, `%` or `@` is destroyed. `#TMA:BAW123:gate #5`
    ///    became `#5`, which no longer starts with `#TM`, so it was silently dropped — and gate
    ///    numbers, frequencies and percentages are ordinary things to type to an aircraft.
    /// 2. Frequency-addressed messages never arrived at all: the `@` pass cut
    ///    `#TMEGLL_TWR:@22850:BAW123 contact tower` down to `@22850:...`. `FSDMessage.shouldForward`
    ///    contains logic for exactly that case — scanning the body for the callsign — which could
    ///    never run, because the line had already been thrown away two passes earlier.
    ///
    /// The regexes predate the line-splitting in `messages(inPayload:)`. Once each line is handled
    /// separately, "skip the junk" means cutting at the *first* marker, and cutting only once — a
    /// second pass can otherwise re-cut a line the first pass already positioned correctly, which is
    /// how a `#TM` line got re-cut at an `@` in its own text.
    public static func normalize(_ line: String) -> String {
        guard let start = line.firstIndex(where: markers.contains) else { return line }
        return String(line[start...])
    }

    /// Port of `FsdMessage(timestamp, packetString)`; only `#TM` lines are messages.
    public static func parseTextMessage(_ normalizedLine: String, timestamp: Date) -> FSDMessage? {
        guard normalizedLine.hasPrefix("#TM") else { return nil }
        let parts = normalizedLine.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let sender = String(parts[0].dropFirst(3))
        let recipient = parts.count > 1 ? parts[1] : ""
        let message = parts.count > 2 ? parts[2...].joined(separator: ":") : ""
        return FSDMessage(timestamp: timestamp, sender: sender, recipient: recipient, message: message)
    }

    /// Splits a TCP payload on `\n`, strips a trailing `\r`, normalises and parses each line.
    ///
    /// Splits on the UTF-8 byte view (not `String.split(separator: Character)`): Swift treats a
    /// `\r\n` pair as a single extended grapheme cluster, so a `Character`-based split on `"\n"`
    /// silently fails to break CRLF-terminated lines. The byte view has no such clustering.
    public static func messages(inPayload payload: [UInt8], timestamp: Date) -> [FSDMessage] {
        guard let text = String(bytes: payload, encoding: .utf8) else { return [] }
        return text.utf8.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap { bytes in
            var line = String(decoding: bytes, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            return parseTextMessage(normalize(line), timestamp: timestamp)
        }
    }

    /// Port of `^(\d|\w|_|-)+$`.
    public static func isValidCallsign(_ s: String) -> Bool {
        s.wholeMatch(of: #/[\w\-]+/#) != nil
    }
}
