import Foundation
import Testing
@testable import DWMBCore

@Suite struct BackupConfigTests {
    func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-backup-\(UUID().uuidString).env")
    }

    @Test func parsesKeyValueLinesSkippingCommentsAndBlanks() {
        let text = """
        # a comment
        DWMB_DISCORD_WEBHOOK_URL = https://discord.com/api/webhooks/1/a=b=c

           # indented comment
        DWMB_DISCORD_USER_ID="42"
        SINGLE='quoted value'
        DWMB_DISCORD_USER_ID=43
        =novalue
        """
        let values = BackupConfig.parse(text)
        #expect(values["DWMB_DISCORD_WEBHOOK_URL"] == "https://discord.com/api/webhooks/1/a=b=c")   // split at the FIRST =
        #expect(values["DWMB_DISCORD_USER_ID"] == "43")                                            // later duplicate wins
        #expect(values["SINGLE"] == "quoted value")
        #expect(values.count == 3)
    }

    @Test func resolvesAValidFile() {
        let c = BackupConfig.resolve(file: ["DWMB_DISCORD_WEBHOOK_URL": "https://discord.com/api/webhooks/1/abc",
                                            "DWMB_DISCORD_USER_ID": "123"], processEnvironment: [:])
        #expect(c == BackupConfig(webhookURL: URL(string: "https://discord.com/api/webhooks/1/abc"), discordUserID: "123"))
    }

    @Test func processEnvironmentOverridesTheFileOnlyWhenNonEmpty() {
        let file = ["DWMB_DISCORD_WEBHOOK_URL": "https://discord.com/api/webhooks/1/file",
                    "DWMB_DISCORD_USER_ID": "1"]
        let env = ["DWMB_DISCORD_WEBHOOK_URL": " https://discord.com/api/webhooks/2/env ",
                   "DWMB_DISCORD_USER_ID": "   "]
        let c = BackupConfig.resolve(file: file, processEnvironment: env)
        #expect(c.webhookURL?.absoluteString == "https://discord.com/api/webhooks/2/env")
        #expect(c.discordUserID == "1", "a blank environment value must not override the file")
        #expect(c.problem == nil)
    }

    @Test func malformedValuesSetProblemAndLeaveTheFieldNil() {
        let c = BackupConfig.resolve(file: ["DWMB_DISCORD_WEBHOOK_URL": "http://discord.com/api/webhooks/1/abc",
                                            "DWMB_DISCORD_USER_ID": "12ab"], processEnvironment: [:])
        #expect(c.webhookURL == nil && c.discordUserID == nil)
        #expect(c.problem == "DWMB_DISCORD_WEBHOOK_URL must be an absolute https:// URL; DWMB_DISCORD_USER_ID must contain only digits")
    }

    @Test func aMissingFileIsAnEmptyConfig() {
        let c = BackupConfig.load(fileURL: tempFile(), processEnvironment: [:])
        #expect(c == BackupConfig())
    }

    @Test func templateIsWrittenOnceParsesEmptyAndIsPrivate() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(BackupConfig.writeTemplateIfMissing(at: url) == true)
        #expect(BackupConfig.writeTemplateIfMissing(at: url) == false)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text == BackupConfig.template)
        #expect(BackupConfig.parse(text).isEmpty, "every template line must be a comment")
        #expect(BackupConfig.load(fileURL: url, processEnvironment: [:]) == BackupConfig())
        #expect(BackupConfig.isWorldReadable(url) == false)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func worldReadableIsDetected() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(BackupConfig.isWorldReadable(url) == true)
        #expect(BackupConfig.isWorldReadable(tempFile()) == false)   // missing file: nothing to warn about
    }

    @Test func realValuesLeftCommentedOutAreReportedAsAProblem() throws {
        // The template ships both keys commented out; filling in the value without deleting the
        // leading '#' is the obvious mistake, and silently "no webhook configured" hides it.
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let text = """
        # DWMB backup delivery
        #DWMB_DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/1/abc
        # yourself → Copy User ID
        #DWMB_DISCORD_USER_ID=42

        """
        try Data(text.utf8).write(to: url)
        let c = BackupConfig.load(fileURL: url, processEnvironment: [:])
        #expect(c.webhookURL == nil && c.discordUserID == nil)
        #expect(c.problem == "DWMB_DISCORD_WEBHOOK_URL and DWMB_DISCORD_USER_ID are commented out — remove the leading '#'")
    }

    @Test func commentedOutHintIsSilentForTheTemplateAndWhenTheKeyIsSetElsewhere() throws {
        // The untouched template placeholders must not trigger the hint (the file parses as empty
        // and stays quiet), and neither must a commented line when the same key is set for real.
        #expect(BackupConfig.commentedOutKeys(BackupConfig.template).isEmpty)
        let text = """
        #DWMB_DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/1/old
        DWMB_DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/2/new
        #DWMB_DISCORD_USER_ID=42
        """
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)
        let fromFile = BackupConfig.load(fileURL: url, processEnvironment: [:])
        #expect(fromFile.webhookURL?.absoluteString == "https://discord.com/api/webhooks/2/new")
        #expect(fromFile.problem == "DWMB_DISCORD_USER_ID is commented out — remove the leading '#'")
        let fromEnv = BackupConfig.load(fileURL: url, processEnvironment: ["DWMB_DISCORD_USER_ID": "7"])
        #expect(fromEnv.discordUserID == "7")
        #expect(fromEnv.problem == nil, "the environment satisfied the key, so the comment is moot")
    }
}
