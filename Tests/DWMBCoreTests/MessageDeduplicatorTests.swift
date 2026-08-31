import Foundation
import Testing
@testable import DWMBCore

@Suite struct MessageDeduplicatorTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    func m(_ text: String, at offset: TimeInterval, sender: String = "EGLL_TWR") -> FSDMessage {
        FSDMessage(timestamp: t0.addingTimeInterval(offset), sender: sender, recipient: "BAW123", message: text)
    }

    @Test func firstMessageIsNeverDuplicate() {
        let d = MessageDeduplicator()
        #expect(!d.isDuplicate(m("hi", at: 0)))
    }

    @Test func sameMessageWithinTwoSecondsIsDuplicate() {
        var d = MessageDeduplicator()
        d.recordForwarded(m("hi", at: 0))
        #expect(d.isDuplicate(m("HI", at: 1.9)))          // case-insensitive
        #expect(!d.isDuplicate(m("hi", at: 2.0)))         // exactly 2 s is not "< 2"
        #expect(!d.isDuplicate(m("hi there", at: 1.0)))
        #expect(!d.isDuplicate(m("hi", at: 1.0, sender: "EGKK_TWR")))
    }

    @Test func onlyRecordedMessagesCount() {
        let d = MessageDeduplicator()
        _ = d.isDuplicate(m("hi", at: 0))
        #expect(!d.isDuplicate(m("hi", at: 0.5)))
    }
}
