import Foundation
import UserNotifications
import DWMBCore

/// Local banner delivery: the backup channel that needs no network at all. A `MessageForwarder`
/// like every other channel — title is the sender, body is the text — so wallops, VATSIM notices
/// and server alerts all render through it unchanged.
///
/// Lives in the app target, not DWMBCore: Core only knows the protocol, and keeping
/// `UserNotifications` out of the tested target avoids the no-bundle trap below in `swift test`.
final class MacNotifier: MessageForwarder, @unchecked Sendable {
    /// `UNUserNotificationCenter.current()` traps in a process with no bundle, which is what
    /// `swift run` produces. The app passes `nil` instead of a notifier when this is false, so a
    /// backup-only Start correctly refuses to run with nothing to deliver through.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    private let logger: DWMBLogger
    private let lock = NSLock()
    private var loggedFailure = false

    init(logger: DWMBLogger) { self.logger = logger }

    /// Asked on Start, never at launch — the same rule as the capture-access prompt. macOS shows
    /// its dialog once; later calls return the stored answer without prompting.
    static func requestAuthorization(logger: DWMBLogger) async {
        guard isAvailable else {
            logger.log("[BACKUP] Mac notifications: unavailable (no app bundle)")
            return
        }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            logger.log("[BACKUP] Mac notifications: \(granted ? "authorized" : "denied")")
        } catch {
            logger.log("[BACKUP] Mac notifications: denied (\(error.localizedDescription))")
        }
    }

    func forward(_ message: FSDMessage) async throws {
        guard Self.isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = message.sender
        content.body = message.message
        content.sound = .default
        // A fresh identifier per banner: reusing one replaces the previous banner instead of
        // adding to it, and two wallops in a row are two things the user must see.
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            // Once per session, not per wallop: a denied permission would otherwise write a line
            // for every message of an outage.
            if markFailureLogged() { logger.log("[BACKUP] Mac notification failed: \(error.localizedDescription)") }
        }
    }

    /// `NSLock.lock`/`unlock` are `noasync` on this SDK, so the critical section is kept in a
    /// synchronous helper rather than inlined in `forward`, which is itself `async`. Returns
    /// whether this call is the one that should log (i.e. the first failure this session).
    private func markFailureLogged() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let first = !loggedFailure
        loggedFailure = true
        return first
    }
}
