import Foundation
import Testing
@testable import DWMBCore

@Suite(.serialized) @MainActor struct BackupChannelsTests {
    func logger() -> DWMBLogger {
        DWMBLogger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-chan-\(UUID().uuidString).txt"))
    }

    @Test func fansOutToTheMacNotifierAndTheDiscordQueue() async throws {
        let mac = FakeForwarder(), hook = FakeForwarder()
        let log = logger()
        let queue = RetryingSender(forwarder: hook, logger: log, retryInterval: .milliseconds(10),
                                   logTag: "BACKUP", itemName: "backup message")
        let channels = BackupChannels(mac: mac, discord: queue, discordOneShot: hook)
        defer { channels.stop(); try? FileManager.default.removeItem(at: log.fileURL) }
        #expect(!channels.isEmpty)
        try await channels.forward(notice("hello"))
        #expect(mac.sent.map(\.message) == ["hello"])
        #expect(await waitUntil { hook.sent.count == 1 })
        #expect(hook.sent.map(\.message) == ["hello"])
    }

    /// Enqueueing always succeeds, so a Discord outage is invisible here — the queue owns retrying.
    @Test func aFailingDiscordDoesNotThrowAndMacStillShows() async throws {
        let mac = FakeForwarder(), hook = FakeForwarder()
        hook.failuresRemaining = .max
        let log = logger()
        let queue = RetryingSender(forwarder: hook, logger: log, retryInterval: .milliseconds(10),
                                   logTag: "BACKUP", itemName: "backup message")
        let channels = BackupChannels(mac: mac, discord: queue, discordOneShot: hook)
        defer { channels.stop(); try? FileManager.default.removeItem(at: log.fileURL) }
        try await channels.forward(notice("hello"))
        #expect(mac.sent.count == 1)
    }

    @Test func macOnlyAndDiscordOnlyBothCount() async throws {
        let mac = FakeForwarder()
        let macOnly = BackupChannels(mac: mac, discord: nil, discordOneShot: nil)
        #expect(!macOnly.isEmpty)
        try await macOnly.forward(notice("m"))
        #expect(mac.sent.count == 1)

        let hook = FakeForwarder()
        let log = logger()
        let queue = RetryingSender(forwarder: hook, logger: log, retryInterval: .milliseconds(10))
        let discordOnly = BackupChannels(mac: nil, discord: queue, discordOneShot: hook)
        defer { discordOnly.stop(); try? FileManager.default.removeItem(at: log.fileURL) }
        #expect(!discordOnly.isEmpty)
        try await discordOnly.forward(notice("d"))
        #expect(await waitUntil { hook.sent.count == 1 })
    }

    @Test func emptyChannelsThrow() async {
        #expect(BackupChannels.none.isEmpty)
        await #expect(throws: DWMBError.api("No backup channel available")) {
            try await BackupChannels.none.forward(notice("lost"))
        }
    }
}
