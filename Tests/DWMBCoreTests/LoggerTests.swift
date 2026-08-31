import Foundation
import Testing
@testable import DWMBCore

@Suite struct LoggerTests {
    @Test func appendsUTCTimestampedLinesAndCreatesDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dwmb-logger-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("sub/log.txt")
        let logger = DWMBLogger(fileURL: file)
        logger.log("hello")
        logger.log("world")
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].wholeMatch(of: #/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z: hello/#) != nil)
        #expect(lines[1].hasSuffix(": world"))
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func defaultPathIsApplicationSupport() {
        let p = DWMBLogger.defaultLogPath.path
        #expect(p.hasSuffix("/Library/Application Support/DontWallopMeBro/log.txt"))
    }
}
