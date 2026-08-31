import Foundation
import Testing
@testable import DWMBCore

@Suite struct FSDLineParserTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func normalizeCutsOnceAtTheEarliestMarker() {
        #expect(FSDLineParser.normalize("garbage#TMA:B:hi") == "#TMA:B:hi")
        #expect(FSDLineParser.normalize("xx$CRSERVER:CLIENT:ATC") == "$CRSERVER:CLIENT:ATC")
        #expect(FSDLineParser.normalize("#TMA:B:hi") == "#TMA:B:hi")
        #expect(FSDLineParser.normalize("junk%DAL123:x") == "%DAL123:x")
        #expect(FSDLineParser.normalize("@N:DAL123:1200") == "@N:DAL123:1200")
        #expect(FSDLineParser.normalize("no markers here") == "no markers here")
    }

    /// The Windows bug this port fixes: four greedy regexes in sequence, each cutting to the *last*
    /// occurrence of its own marker, destroyed any message whose text contained one. Every line here
    /// was silently dropped by the original client.
    @Test func markersInsideTheMessageBodyNoLongerDestroyIt() throws {
        let cases = [
            ("#TMSWA123:BAW123:gate #5 please", "gate #5 please"),
            ("#TMSWA123:BAW123:call me @ 121.5", "call me @ 121.5"),
            ("#TMSWA123:BAW123:100% ready", "100% ready"),
            ("#TMSWA123:BAW123:cost is $50", "cost is $50"),
            ("#TMSWA123:BAW123:# @ % $ all four", "# @ % $ all four"),
        ]
        for (line, expectedBody) in cases {
            let messages = FSDLineParser.messages(inPayload: Array((line + "\r\n").utf8), timestamp: now)
            let message = try #require(messages.first, "dropped entirely: \(line)")
            #expect(message.message == expectedBody)
            #expect(message.shouldForward(forCallsign: "BAW123"), "not forwarded: \(line)")
        }
    }

    /// The second half of the same bug: the `@` pass cut frequency-addressed lines down to
    /// `@22850:...`, so `shouldForward`'s handling of `@` recipients could never run.
    @Test func frequencyAddressedMessagesSurviveToTheForwardCheck() throws {
        let line = "#TMEGLL_TWR:@22850:BAW123 contact tower"
        let messages = FSDLineParser.messages(inPayload: Array((line + "\r\n").utf8), timestamp: now)
        let message = try #require(messages.first, "frequency-addressed message was dropped")
        #expect(message.sender == "EGLL_TWR")
        #expect(message.recipient == "@22850")
        #expect(message.shouldForward(forCallsign: "BAW123"))
        // Still addressed to a callsign, not ours.
        let other = FSDLineParser.messages(inPayload: Array("#TMEGLL_TWR:@22850:DAL456 contact tower\r\n".utf8),
                                           timestamp: now)
        #expect(try #require(other.first).shouldForward(forCallsign: "BAW123") == false)
    }

    @Test func parsesTextMessageWithColonsInBody() throws {
        let m = try #require(FSDLineParser.parseTextMessage("#TMEGLL_TWR:BAW123:contact me on 118.5: now", timestamp: now))
        #expect(m.sender == "EGLL_TWR")
        #expect(m.recipient == "BAW123")
        #expect(m.message == "contact me on 118.5: now")
        #expect(m.timestamp == now)
    }

    @Test func nonTextMessageLinesAreIgnored() {
        #expect(FSDLineParser.parseTextMessage("$CRSERVER:BAW123:ATC", timestamp: now) == nil)
        #expect(FSDLineParser.parseTextMessage("#DLSERVER:BAW123", timestamp: now) == nil)
        #expect(FSDLineParser.parseTextMessage("", timestamp: now) == nil)
    }

    @Test func missingFieldsBecomeEmptyStrings() throws {
        let m = try #require(FSDLineParser.parseTextMessage("#TMONLY", timestamp: now))
        #expect(m.sender == "ONLY" && m.recipient == "" && m.message == "")
    }

    @Test func splitsPayloadOnNewlinesAndDropsCarriageReturns() {
        let payload = Array("#TMA:B:one\r\n$CRSERVER:B:ATC\r\n#TMC:B:two\r\n".utf8)
        let msgs = FSDLineParser.messages(inPayload: payload, timestamp: now)
        #expect(msgs.map(\.message) == ["one", "two"])
        #expect(msgs.map(\.sender) == ["A", "C"])
    }

    @Test func invalidUTF8DoesNotCrash() {
        let msgs = FSDLineParser.messages(inPayload: [0xff, 0xfe, 0x23], timestamp: now)
        #expect(msgs.isEmpty)
    }

    @Test func callsignValidation() {
        #expect(FSDLineParser.isValidCallsign("BAW123"))
        #expect(FSDLineParser.isValidCallsign("N-123_A"))
        #expect(!FSDLineParser.isValidCallsign(""))
        #expect(!FSDLineParser.isValidCallsign("BAW 123"))
        #expect(!FSDLineParser.isValidCallsign("BAW*"))
    }
}

@Suite struct ForwardRuleTests {
    func msg(_ s: String, _ r: String, _ m: String) -> FSDMessage {
        FSDMessage(timestamp: Date(), sender: s, recipient: r, message: m)
    }

    @Test func forwardsMessagesAddressedToCallsign() {
        #expect(msg("EGLL_TWR", "BAW123", "hello").shouldForward(forCallsign: "BAW123"))
        #expect(msg("EGLL_TWR", "baw123", "hello").shouldForward(forCallsign: "BAW123"))
    }

    @Test func forwardsFrequencyMessagesThatStartWithCallsign() {
        #expect(msg("EGLL_TWR", "@22850", "BAW123 contact tower").shouldForward(forCallsign: "BAW123"))
        #expect(msg("EGLL_TWR", "@22850", "BAW123, contact tower").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "@22850", "BAW1234 contact tower").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "@22850", "BAW123").shouldForward(forCallsign: "BAW123"))
    }

    @Test func ignoresServerFpDataAndOwnMessages() {
        #expect(!msg("SERVER", "BAW123", "welcome").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "server", "BAW123 x").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "FP", "BAW123 x").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "DATA", "BAW123 x").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("BAW123", "BAW123", "BAW123 talking to myself").shouldForward(forCallsign: "BAW123"))
        #expect(!msg("EGLL_TWR", "DLH456", "hello").shouldForward(forCallsign: "BAW123"))
    }
}
