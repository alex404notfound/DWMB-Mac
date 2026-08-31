import Foundation

/// Port of the "Duplicate message detected within 2 seconds" check in `DWMBClient`.
public struct MessageDeduplicator: Sendable {
    private var last: FSDMessage?

    public init() {}

    public func isDuplicate(_ m: FSDMessage) -> Bool {
        guard let last else { return false }
        func eq(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        return eq(last.sender, m.sender)
            && eq(last.recipient, m.recipient)
            && eq(last.message, m.message)
            && m.timestamp.timeIntervalSince(last.timestamp) < 2.0
    }

    /// Call only after a successful forward (the Windows client updates `lastMessage` there).
    public mutating func recordForwarded(_ m: FSDMessage) { last = m }
}
