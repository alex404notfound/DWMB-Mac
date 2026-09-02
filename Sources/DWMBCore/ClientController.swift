import Foundation
import Observation

public protocol CaptureFactory: Sendable {
    func eligibleDevices() throws -> [CaptureDevice]
    func makeCapture(for device: CaptureDevice) -> PacketCapturing
    /// BSD name of the interface backing the default route, or nil if it cannot be determined.
    /// Defaulted so existing factories keep compiling; overridable so the auto-selection path in
    /// `beginCapture` is reachable from tests without touching the machine's real network state.
    func primaryInterfaceName() -> String?
}

public extension CaptureFactory {
    func primaryInterfaceName() -> String? { CaptureDevices.primaryInterfaceName() }
}

public struct LivePcapCaptureFactory: CaptureFactory {
    public init() {}
    public func eligibleDevices() throws -> [CaptureDevice] { try CaptureDevices.eligible() }
    public func makeCapture(for device: CaptureDevice) -> PacketCapturing { PacketCapture(device: device) }
}

/// Owns the `start()` continuation for a pending adapter choice.
///
/// A reference type so that a request the UI drops on the floor — a sheet dismissed by swiping,
/// pressing Escape, or setting `deviceRequest = nil` directly — still resumes `start()` from its
/// `deinit` instead of leaving it suspended forever. It also makes `choose` idempotent: resuming a
/// `CheckedContinuation` twice traps, and a UI that fires both a button action and a dismiss handler
/// would otherwise crash the app.
private final class SelectionContinuation {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CaptureDevice?, Never>?

    init(_ continuation: CheckedContinuation<CaptureDevice?, Never>) {
        self.continuation = continuation
    }

    func resume(_ device: CaptureDevice?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: device)
    }

    deinit { resume(nil) }
}

/// Handed to the UI when more than one adapter is eligible. Call `choose` once the user has picked
/// (or cancelled); dropping the request without choosing is treated as a cancellation.
public struct DeviceSelectionRequest: Identifiable {
    public let id = UUID()
    public let devices: [CaptureDevice]
    private let continuation: SelectionContinuation

    fileprivate init(devices: [CaptureDevice], continuation: CheckedContinuation<CaptureDevice?, Never>) {
        self.devices = devices
        self.continuation = SelectionContinuation(continuation)
    }

    /// Resumes the suspended `start()`. `nil` cancels. Calls after the first are ignored.
    public func choose(_ device: CaptureDevice?) { continuation.resume(device) }
}

/// Server-path health as the window shows it. Derived from `ServerHealthMonitor` plus the
/// registration state in `refreshServerStatus()`; never set independently.
public enum ServerStatus: Equatable, Sendable {
    case idle
    case online
    case unreachable(since: Date)
    /// Reachable, but this client's wallops are on backup until the re-registration loop succeeds
    /// — it is capturing in backup-only mode. (It may still hold a registration from an earlier
    /// Start whose capture failed; that one is not delivering this session's wallops either.)
    case registrationPending
}

/// Which backup channels the current session has, for the window's "Backup:" line.
public enum BackupState: Equatable, Sendable {
    case idle
    case active(discord: Bool, mac: Bool, problem: String?)
}

/// Port of the static `DWMBClient` class + the parts of `ApiManager` that own state.
@MainActor @Observable
public final class ClientController {
    // Inputs
    public var callsign = ""
    public var registrationCode = ""
    public var useTestServer = false

    // Outputs
    public private(set) var isRegistered = false
    public private(set) var isCapturing = false
    /// The spec's `registering` state: true from the moment `start()` is entered until it returns.
    ///
    /// Nothing else observable changes while `api.register` is in flight, so without this a Start
    /// button bound to `isRegistered`/`isCapturing` stays enabled for the whole network round-trip.
    /// Preferred over a `phase` enum because the controller already publishes `isRegistered` and
    /// `isCapturing` separately (that is what the Windows UI binds to, and Task 11 mirrors it): an
    /// enum would be a second, redundant encoding of the same state that could drift out of step,
    /// while the UI predicate here is a single `isStarting || isCapturing`.
    public private(set) var isStarting = false
    public private(set) var inputsLocked = false
    public private(set) var forwardStatus = ForwardStatus()
    public var deviceRequest: DeviceSelectionRequest?
    /// Adapter the current capture is running on, for display. Set when a capture starts; cleared by
    /// `stop()`. Exists so an auto-selected adapter is visible in the UI rather than log-only.
    public private(set) var selectedDeviceName: String?
    /// Capturing without a live server registration: the server was down at Start, or it forgot
    /// us mid-session. Wallops go to backup; a loop retries registration. Set in Task 9.
    public private(set) var isBackupOnly = false
    public private(set) var serverStatus: ServerStatus = .idle
    public private(set) var backupState: BackupState = .idle
    /// Where backup.env is read from. Public so the UI can reveal it and tests can redirect it.
    public let backupConfigURL: URL

    public let logger: DWMBLogger

    @ObservationIgnored private let makeAPI: @Sendable (URL) -> DWMBAPI
    @ObservationIgnored private let captureFactory: CaptureFactory
    @ObservationIgnored private let heartbeatInterval: Duration
    @ObservationIgnored private var api: DWMBAPI?
    @ObservationIgnored private var capture: PacketCapturing?
    @ObservationIgnored private var pipeline: MessagePipeline?
    @ObservationIgnored private var watchdog: ConnectionWatchdog?
    @ObservationIgnored private var noticeSender: RetryingSender?
    @ObservationIgnored private let watchdogThreshold: Duration
    @ObservationIgnored private let watchdogCheckInterval: Duration
    @ObservationIgnored private let noticeRetryInterval: Duration
    @ObservationIgnored private let heartbeat = TaskHandle()
    @ObservationIgnored private let registrationRetry = TaskHandle()
    /// The last rejection detail the retry loop logged, so a server that keeps saying the same
    /// thing once a minute is logged once, not once a minute.
    @ObservationIgnored private var lastRegistrationRejection: String?
    @ObservationIgnored private let localNotifier: MessageForwarder?
    @ObservationIgnored private let makeDiscordSender: @Sendable (URL, String?) -> MessageForwarder
    @ObservationIgnored private let registrationRetryInterval: Duration
    /// The environment `backup.env` is resolved against. Injectable so the tests do not inherit the
    /// developer's own `DWMB_DISCORD_WEBHOOK_URL` — exported for `swift run`, it would otherwise
    /// hand every controller test a Discord channel it never asked for.
    @ObservationIgnored private let processEnvironment: [String: String]
    @ObservationIgnored private var channels: BackupChannels?
    @ObservationIgnored private var resilient: ResilientForwarder?
    @ObservationIgnored private var health = ServerHealthMonitor()
    /// The in-flight "server unreachable" Discord one-shot. `true` when it got through, which is
    /// the condition for posting the matching "back online" — see `sendServerAlert`.
    @ObservationIgnored private var downAlert: Task<Bool, Never>?

    /// Incremented on every capture start. A stopped session's pipeline keeps draining its queue in
    /// the background (see `stop()`), and a dead reader thread reports its error asynchronously, so
    /// both channels carry the session they belong to and are ignored once superseded. Without this,
    /// a late failure from the previous session would overwrite the `forwardStatus` that the new
    /// session just reset to zero — the port's stand-in for `DWMBClient.ResetForwardStatus()`.
    /// Internal `get` (not `private`) only so the snapshot-ordering test can address the live
    /// session without depending on the counter's absolute value.
    @ObservationIgnored private(set) var session = 0

    public init(logger: DWMBLogger = DWMBLogger(),
                makeAPI: @escaping @Sendable (URL) -> DWMBAPI = { DWMBAPIClient(serverURL: $0) },
                captureFactory: CaptureFactory = LivePcapCaptureFactory(),
                heartbeatInterval: Duration = .seconds(55),
                watchdogThreshold: Duration = .seconds(30),
                watchdogCheckInterval: Duration = .seconds(5),
                noticeRetryInterval: Duration = .seconds(30),
                localNotifier: MessageForwarder? = nil,
                backupConfigURL: URL = BackupConfig.defaultFileURL,
                makeDiscordSender: @escaping @Sendable (URL, String?) -> MessageForwarder = {
                    DiscordWebhookSender(webhookURL: $0, mentionUserID: $1)
                },
                registrationRetryInterval: Duration = .seconds(60),
                processEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        self.logger = logger
        self.makeAPI = makeAPI
        self.captureFactory = captureFactory
        self.heartbeatInterval = heartbeatInterval
        self.watchdogThreshold = watchdogThreshold
        self.watchdogCheckInterval = watchdogCheckInterval
        self.noticeRetryInterval = noticeRetryInterval
        self.localNotifier = localNotifier
        self.backupConfigURL = backupConfigURL
        self.makeDiscordSender = makeDiscordSender
        self.registrationRetryInterval = registrationRetryInterval
        self.processEnvironment = processEnvironment
    }

    /// A controller dropped without `stop()` (its window closed, a test finishing) must not leave an
    /// immortal timer beating against the server. Mirrors `MessagePipeline.deinit` and
    /// `PacketCapture.deinit { stop() }`. `deinit` cannot touch main-actor-isolated mutable state,
    /// which is why the task handles live in `TaskHandle` boxes rather than in `var`s here.
    deinit { heartbeat.cancel(); registrationRetry.cancel() }

    // MARK: Start

    /// Port of `DWMBClient.MainApp` + `BeginCapture`.
    public func start() async -> Result<Void, DWMBError> {
        // Re-entrancy guard. Windows gets this for free: `MainApp` runs synchronously on the UI
        // thread and blocks the message pump, so btnStart cannot fire twice. Making `start()` async
        // removed that protection and nothing replaced it: a second Start (a double-click during the
        // registration round-trip, or a stale binding) would re-register, bump `session`, and — if
        // its capture then failed to start — strand the first session's capture and pipeline,
        // forwarding forever with no way to stop them. See `clearCapturingUnlessASessionSurvives()`.
        //
        // Reports `.failure` rather than an idempotent `.success(())`: a success return would have
        // the UI lock inputs and claim a capture this call did not create (and that may never exist,
        // if the in-flight start then fails). It follows `stop()`'s Windows-derived idiom for a call
        // that did nothing — log a plain sentence, report the no-op to the caller.
        guard !isStarting && !isCapturing else {
            logger.log("Client is already starting or capturing.  Nothing to start.")
            return .failure(.alreadyRunning)
        }
        isStarting = true
        // Cleared on every *return*. `start()` can also suspend indefinitely at the adapter picker
        // below, on a CheckedContinuation that cancellation cannot interrupt; `DeviceSelectionRequest`
        // resumes with nil from its box's deinit, so a sheet that is dismissed and released recovers.
        // The residual contract for Task 11's UI: a request that is published must eventually be
        // either chosen or released — holding one forever parks `start()` and, with it, `isStarting`.
        defer { isStarting = false }
        logger.log("Starting DWMBClient MainApp")
        guard FSDLineParser.isValidCallsign(callsign) else {
            logger.log("[DWMB_API_ERROR] - Callsign contained impermissible characters")
            return .failure(.invalidCallsign)
        }
        logger.log("Client was started with the following arguments: \(callsign) \(registrationCode)")
        // Before registration, so a server that is down at Start has somewhere to send to.
        let channels = loadBackupChannels()
        self.channels = channels
        do {
            let environment: ServerEnvironment = useTestServer ? .development : .production
            let url = try ServerConfig.serverURL(for: environment)
            let api = makeAPI(url)
            self.api = api
            logger.log("[INFO] Server configured (\(environment.rawValue)): \(url.absoluteString)")

            let registration: RegistrationResponse
            do {
                registration = try await api.register(token: registrationCode, callsign: callsign)
            } catch let DWMBError.registrationFailed(detail) {
                logger.log("[DWMB_API_ERROR] - Client failed to register with the server. \(detail)")
                // Deliberately does NOT clear `isRegistered`. From idle it is already false, so the
                // old assignment was a no-op there; but a *re*-registration that fails while we
                // already hold one (register succeeded, capture did not, user pressed Start again)
                // would have cleared it while the earlier registration was still live server-side
                // and its heartbeat still ticking. With inputs locked (see the divergence note
                // below) that stranded the user: `deregister()` refuses on `isRegistered`, and the
                // inputs cannot be edited — a dead end needing a restart, with the registration
                // still live on the server.
                discardBackupChannels()
                return .failure(.registrationFailed(detail: detail))
            } catch let DWMBError.serverUnreachable(detail) {
                logger.log("[DWMB_API_ERROR] - Server unreachable at start: \(detail)")
                guard !channels.isEmpty else {
                    discardBackupChannels()
                    return .failure(.serverUnreachable(detail: detail))
                }
                // Backup-only mode: capture anyway, deliver through backup, keep trying to register.
                // The "down" alert waits until the capture is running — a Start that then fails
                // at the adapter must not announce an outage it never covered.
                isBackupOnly = true
                inputsLocked = true
                do {
                    try await beginCapture(server: nil)
                } catch {
                    isBackupOnly = false
                    if !isRegistered { inputsLocked = false }    // no registration to protect
                    throw error                                   // the outer handlers log and clean up
                }
                // `Duration`'s own description renders "60.0 seconds"; the spec pins "every 60 s.".
                let secs = Double(registrationRetryInterval.components.seconds)
                    + Double(registrationRetryInterval.components.attoseconds) / 1e18
                logger.log("[REGISTER] Capturing in backup-only mode; retrying registration every \(String(format: "%g", secs)) s.")
                applyHealth(reachable: false, detail: detail)
                startRegistrationRetry(api: api)
                return .success(())
            }
            isRegistered = true
            // Deliberate, documented divergence from the Windows client: `btnStart_Click` calls
            // `LockInputs()` only when `MainApp` reports success (MainWindow.cs:86), so a
            // registration that succeeds while the capture does not start (no adapter, picker
            // cancelled, BPF denied) leaves the callsign/code/test-server inputs editable even
            // though the client IS registered server-side. The spec governs here ("Inputs ... are
            // disabled while registered/capturing and re-enabled after a successful deregister")
            // because the Windows behaviour is a latent bug: with the code still editable the user
            // can change it and then deregister with the wrong one, which fails and strands their
            // registration server-side.
            inputsLocked = true
            // `ApiManager.Register` starts the heartbeat timer on success, before `BeginCapture` runs,
            // and it keeps ticking if the capture then fails to start.
            startHeartbeat(api: api, token: registration.token)
            applyHealth(reachable: true)          // registration answered: the server is up

            try await beginCapture(server: APIForwarder(api: api, token: registration.token))
            return .success(())
        } catch let error as DWMBError {
            switch error {
            case .adapterSelectionCancelled: logger.log("[INFO] Start aborted: \(error.errorDescription ?? "")")
            case .configuration, .noAdapter: logger.log("[CONFIG-ERROR] \(error.errorDescription ?? "")")
            case .capture: logger.log("[CRASH] - Failed to start capture: \(error.errorDescription ?? "")")
            default: logger.log("[CRASH] - An unexpected error occurred: \(error.errorDescription ?? "")")
            }
            clearCapturingUnlessASessionSurvives()
            return .failure(error)
        } catch {
            // Windows logs `ex.Message` here (DWMBClient.cs:130), and the sibling handler above uses
            // `errorDescription`; `\(error)` would print the raw case instead.
            logger.log("[CRASH] - An unexpected error occurred: \(error.localizedDescription)")
            clearCapturingUnlessASessionSurvives()
            return .failure(.unexpected(error.localizedDescription))
        }
    }

    /// Windows clears `IsCapturing` unconditionally when `MainApp` fails (DWMBClient.cs:113-131).
    /// Doing that here can be unsafe: `stop()` short-circuits on `guard isCapturing`, so clearing the
    /// flag while an EARLIER session's capture is still open would strand its reader thread and its
    /// pipeline — still forwarding to Discord, with no way for the user to stop them, while the UI
    /// shows a clean idle status. `capture` is assigned only together with `isCapturing = true`, so a
    /// non-nil `capture` here means exactly that, and the flag must stay set so `stop()` can reach it.
    ///
    /// The re-entrancy guard at the top of `start()` already makes that unreachable; this is the
    /// backstop that keeps the invariant — *after a failed `start()`, either nothing is capturing or
    /// `stop()` can still stop it* — true by construction rather than by the guard alone.
    private func clearCapturingUnlessASessionSurvives() {
        if capture == nil {
            isCapturing = false
            discardBackupChannels()
        }
    }

    private func beginCapture(server: MessageForwarder?) async throws {
        let devices = try captureFactory.eligibleDevices()
        guard !devices.isEmpty else {
            logger.log("[CAPTURE] No suitable network adapter found.")
            throw DWMBError.noAdapter
        }
        let device: CaptureDevice
        if devices.count == 1 {
            device = devices[0]
        } else if let primary = CaptureDevices.preferred(named: captureFactory.primaryInterfaceName(),
                                                         from: devices) {
            // Divergence from Windows, requested by the user after seeing the picker in real use:
            // when the host's own default route runs over one of the candidates, that is the adapter
            // carrying the VATSIM connection, so ask nobody. It stays correct when the route is a
            // VPN tunnel, because the primary interface follows the route rather than the hardware.
            //
            // The picker below is kept, not dead: it still runs when several adapters qualify and
            // none of them is the primary — a machine with no default route, or one routing through
            // an interface libpcap did not offer us. `selectedDeviceName` publishes the outcome so a
            // wrong guess is visible in the window instead of only in the log, which is the one thing
            // choosing silently costs the user.
            logger.log("[CAPTURE] Auto-selected the primary network adapter: \(primary.displayName)")
            device = primary
        } else {
            let chosen = await withCheckedContinuation { continuation in
                deviceRequest = DeviceSelectionRequest(devices: devices, continuation: continuation)
            }
            deviceRequest = nil
            guard let chosen else { throw DWMBError.adapterSelectionCancelled }
            device = chosen
        }

        // A fresh pipeline per start is load-bearing, not a style choice: it is how the port
        // reproduces the Windows client re-reading `callsign` under `stateLock` on every packet
        // (a new pipeline captures the current one) and calling `ResetForwardStatus()` at capture
        // start (a new pipeline starts at zero, and `forwardStatus` below is reset to match).
        session &+= 1
        let session = self.session
        let backup = channels ?? .none
        // The one forwarder this session's pipeline and notice queue see. Its outcome callback is
        // the health monitor's main input; it carries the session so a late report from a pipeline
        // we already abandoned is dropped, like applyForwardStatus.
        let resilient = ResilientForwarder(server: server, backup: backup, logger: logger) { [weak self] outcome in
            Task { @MainActor in self?.serverOutcome(outcome, session: session) }
        }
        let pipeline = MessagePipeline(callsign: callsign, forwarder: resilient,
                                       logger: logger) { [weak self] status in
            // `onStatusChanged` runs on the pipeline's consumer task, not the main actor.
            Task { @MainActor in self?.applyForwardStatus(status, session: session) }
        }
        let capture = captureFactory.makeCapture(for: device)
        // Notices ride the same forwarder: during an outage they reach the user through backup
        // instead of waiting in the queue for the server, and with no backup configured the
        // rethrown server error makes the queue retry exactly as it did before.
        //
        // Session-scoped like the pipeline: the callbacks carry `session` and hop to the main
        // actor, where connectionLost/Restored drop anything from a superseded or stopped session
        // — the applyForwardStatus / captureFailed pattern.
        let noticeSender = RetryingSender(forwarder: resilient, logger: logger, retryInterval: noticeRetryInterval)
        let watchdog = ConnectionWatchdog(threshold: watchdogThreshold,
                                          checkInterval: watchdogCheckInterval,
                                          onLost: { [weak self] lastSeen in
            Task { @MainActor in self?.connectionLost(since: lastSeen, session: session) }
        }, onRestored: { [weak self] date in
            Task { @MainActor in self?.connectionRestored(at: date, session: session) }
        })
        forwardStatus = ForwardStatus()
        do {
            try capture.start(onPacket: { linkType, packet in
                if let payload = PacketDecoder.tcpPayload(linkType: linkType, packet: packet) {
                    watchdog.ping()
                    pipeline.ingest(payload: payload)
                }
            }, onError: { [weak self] message in
                // Also raised from a foreign thread (the libpcap reader), so hop to the main actor.
                Task { @MainActor in self?.captureFailed(message, session: session) }
            })
        } catch {
            await pipeline.finish()
            watchdog.stop()
            noticeSender.stop()
            throw error
        }
        self.capture = capture
        self.pipeline = pipeline
        self.watchdog = watchdog
        self.noticeSender = noticeSender
        self.resilient = resilient
        isCapturing = true
        // Set here rather than at the point of choice: assigning it earlier would leave a stale
        // adapter showing in the window after a `capture.start()` that threw.
        selectedDeviceName = device.friendlyName ?? device.name
        refreshServerStatus()
        // Windows logs this once `device.Open()` has succeeded and the filter is applied
        // (DWMBClient.cs:317-319). `PacketCapture.start` merges open + filter + reader start into one
        // call, so the line lands after that call succeeds: a device that could not be opened logs no
        // "Starting..." line, exactly as on Windows, where an `Open` failure never reaches line 319.
        logger.log("Starting FSD packet capture on device: \(device.displayName)")
        logger.log("FSD packet capture started (background).")
    }

    /// Applies a status snapshot from the pipeline, dropping the ones that must not be shown.
    ///
    /// Internal rather than `private` so the ordering rule below can be tested directly: each
    /// snapshot is delivered by its own `Task { @MainActor in ... }`, and independent tasks cannot be
    /// forced into a chosen order from outside.
    func applyForwardStatus(_ status: ForwardStatus, session: Int) {
        guard session == self.session else { return }   // a pipeline we already abandoned
        // Monotonic within a session: `MessagePipeline.recordFailure` only ever increments, so a
        // snapshot that does not advance the count is one that overtook a later one on the way to the
        // main actor. Applying it would leave the UI showing permanently fewer failures than happened.
        guard status.failures > forwardStatus.failures else { return }
        forwardStatus = status
    }

    /// Called (on the main actor) when the reader thread dies on a libpcap read error.
    /// The capture is already closed; tear down the rest of the session state.
    private func captureFailed(_ message: String, session: Int) {
        // The session check comes first: a superseded capture's reader dying is not a user-visible
        // event (we replaced that capture ourselves), and logging it would report a dead session's
        // death as though the live one had just failed.
        guard session == self.session else { return }   // a capture we already replaced
        logger.log("[CAPTURE-ERROR] Capture stopped unexpectedly: \(message)")
        // The user may have stopped between the reader dying and this hop landing; `stop()` would
        // then log "Client was not capturing.  Nothing to stop." for something they never did.
        if isCapturing { stop() }
    }

    /// Watchdog verdicts, delivered on the main actor. Both guards mirror `captureFailed`: the
    /// session check drops a superseded session's watchdog, and `isCapturing` drops a callback
    /// that was already hopping when the user stopped (stop() does not bump `session`).
    ///
    /// Internal rather than `private`, mirroring `applyForwardStatus`, so the guards below can be
    /// tested directly instead of only through a real watchdog hop.
    ///
    /// `callsign` is read live rather than captured per-session: inputs are locked for the whole
    /// life of a capture, so it cannot differ from the value the session started with.
    func connectionLost(since lastSeen: Date, session: Int) {
        guard session == self.session, isCapturing else { return }
        let since = DWMBLogger.timestamp(lastSeen)
        logger.log("[FSD] VATSIM connection lost — no FSD traffic since \(since)")
        noticeSender?.send(FSDMessage(timestamp: lastSeen, sender: "DWMB", recipient: callsign,
                                      message: "VATSIM connection lost — no FSD traffic since \(since)"))
    }

    func connectionRestored(at date: Date, session: Int) {
        guard session == self.session, isCapturing else { return }
        logger.log("[FSD] VATSIM connection restored.")
        noticeSender?.send(FSDMessage(timestamp: date, sender: "DWMB", recipient: callsign,
                                      message: "VATSIM connection restored at \(DWMBLogger.timestamp(date))"))
    }

    // MARK: Backup channels

    /// Reads backup.env and builds this Start's channels. Never logs the webhook URL.
    private func loadBackupChannels() -> BackupChannels {
        BackupConfig.writeTemplateIfMissing(at: backupConfigURL)
        if BackupConfig.isWorldReadable(backupConfigURL) {
            logger.log("[BACKUP-CONFIG] backup.env is readable by other users; consider chmod 600.")
        }
        let config = BackupConfig.load(fileURL: backupConfigURL, processEnvironment: processEnvironment)
        if let problem = config.problem { logger.log("[BACKUP-CONFIG] \(problem)") }
        var discord: RetryingSender?
        var oneShot: MessageForwarder?
        if let url = config.webhookURL {
            let sender = makeDiscordSender(url, config.discordUserID)
            oneShot = sender
            discord = RetryingSender(forwarder: sender, logger: logger, retryInterval: noticeRetryInterval,
                                     logTag: "BACKUP", itemName: "backup message")
            logger.log("[BACKUP] Loaded backup.env: Discord webhook configured, mention \(config.discordUserID == nil ? "off" : "on")")
        } else {
            logger.log("[BACKUP] No Discord webhook configured (backup.env) — Mac notifications only.")
        }
        backupState = .active(discord: discord != nil, mac: localNotifier != nil, problem: config.problem)
        return BackupChannels(mac: localNotifier, discord: discord, discordOneShot: oneShot)
    }

    /// Queued backup deliveries die with the session, like notices: stopping is a deliberate end
    /// of coverage, and a failed Start never had coverage.
    private func discardBackupChannels() {
        channels?.stop()
        channels = nil
        resilient = nil
        backupState = .idle
    }

    // MARK: Server health

    /// Outcomes from the session's ResilientForwarder, on the main actor. Same two guards as
    /// `connectionLost`: a superseded session's report is dropped, and so is one that was already
    /// hopping when the user stopped. Internal, not private, so the guards can be tested directly.
    func serverOutcome(_ outcome: ServerOutcome, session: Int) {
        guard session == self.session, isCapturing else { return }
        switch outcome {
        case .ok: applyHealth(reachable: true)
        case .unreachable(let text): applyHealth(reachable: false, detail: text)
        case .rejected(let status, _):
            applyHealth(reachable: true)              // it answered — it just does not know us
            registrationLost(status: status)
        }
    }

    /// Heartbeat results, on the main actor. Applied whenever registered — a registered client
    /// whose capture never started still gets a truthful "Server:" line — but alerts only go out
    /// while capturing (see `sendServerAlert`).
    func heartbeatOutcome(_ result: HeartbeatResult) {
        guard isRegistered else { return }
        switch result {
        case .ok: applyHealth(reachable: true)
        case .unreachable(let text): applyHealth(reachable: false, detail: text)
        case .rejected(let status):
            applyHealth(reachable: true)
            registrationLost(status: status)
        }
    }

    /// The server answered a heartbeat or forward with a 4xx: it is up but has forgotten this
    /// registration — expected after any outage longer than the server's heartbeat window. Drop
    /// to backup-only and re-register; without this every wallop would silently go to backup
    /// while the window said "online".
    private func registrationLost(status: Int) {
        guard isRegistered, isCapturing, let api else { return }
        logger.log("[REGISTER] Server no longer recognises this registration (HTTP \(status)) — re-registering.")
        isRegistered = false
        stopHeartbeat()
        isBackupOnly = true
        resilient?.setServer(nil)
        refreshServerStatus()
        startRegistrationRetry(api: api)
    }

    // MARK: Re-registration

    /// Runs while capturing without a registration. Each tick re-registers with the typed code;
    /// the outcome hops to the main actor carrying the session, like every other callback.
    /// Captures `self` weakly and checks it before the network call, so a dropped controller
    /// makes at most one more sleep, never another registration.
    private func startRegistrationRetry(api: DWMBAPI) {
        let interval = registrationRetryInterval
        let session = self.session
        let code = registrationCode
        let callsign = self.callsign
        registrationRetry.replace(with: Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled || self == nil { return }
                let outcome: Result<RegistrationResponse, DWMBError>
                do { outcome = .success(try await api.register(token: code, callsign: callsign)) }
                catch let error as DWMBError { outcome = .failure(error) }
                catch { outcome = .failure(.unexpected(error.localizedDescription)) }
                let done = await MainActor.run {
                    self?.registrationRetryOutcome(outcome, api: api, session: session) ?? true
                }
                if done { return }
            }
        })
    }

    /// Returns true when the loop should end. Internal, like `serverOutcome`, for the tests.
    func registrationRetryOutcome(_ outcome: Result<RegistrationResponse, DWMBError>,
                                  api: DWMBAPI, session: Int) -> Bool {
        guard session == self.session, isCapturing, isBackupOnly else { return true }
        switch outcome {
        case .success(let registration):
            isRegistered = true
            isBackupOnly = false
            inputsLocked = true
            lastRegistrationRejection = nil
            startHeartbeat(api: api, token: registration.token)
            resilient?.setServer(APIForwarder(api: api, token: registration.token))
            logger.log("[REGISTER] Registration succeeded — forwarding through the server again.")
            applyHealth(reachable: true)
            return true
        case .failure(.serverUnreachable(let detail)):
            applyHealth(reachable: false, detail: detail)
            return false
        case .failure(let error):
            // The server answered but said no — mid-restart with an empty user table, or the code
            // was revoked. Keep trying (harmless once a minute); say so once per distinct reason.
            let detail: String
            if case .registrationFailed(let d) = error { detail = d } else { detail = error.errorDescription ?? "\(error)" }
            if detail != lastRegistrationRejection {
                lastRegistrationRejection = detail
                logger.log("[REGISTER] Registration rejected: \(detail) — will keep retrying.")
            }
            applyHealth(reachable: true)
            return false
        }
    }

    private func applyHealth(reachable: Bool, detail: String = "") {
        let transition = health.report(reachable: reachable)
        refreshServerStatus()
        switch transition {
        case nil:
            break
        case .wentDown(let since):
            logger.log("[SERVER] DWMB server unreachable — \(detail)")
            sendServerAlert(down: true, message: FSDMessage(
                timestamp: since, sender: "DWMB", recipient: callsign,
                message: "DWMB server unreachable since \(DWMBLogger.timestamp(since)) — wallops are being delivered by backup"))
        case .cameUp(let at):
            logger.log("[SERVER] DWMB server back online.")
            sendServerAlert(down: false, message: FSDMessage(
                timestamp: at, sender: "DWMB", recipient: callsign,
                message: "DWMB server back online at \(DWMBLogger.timestamp(at))"))
        }
    }

    /// The monitor and its alert task belong to a live session and must never outlive one. Shared by
    /// `stop()` and by a successful `deregister()` so the two cannot drift: `stop()` returns early
    /// when nothing is capturing, so a client that registered but failed to capture — whose
    /// heartbeat keeps driving the line, correctly, right up to the deregister — would otherwise
    /// keep publishing a stale `serverStatus` while idle, and hand the next Start an `.offline`
    /// monitor that turns its first success into a "back online" for an outage nobody is in.
    private func resetServerHealth() {
        downAlert?.cancel()
        downAlert = nil
        health = ServerHealthMonitor()
        serverStatus = .idle
    }

    private func refreshServerStatus() {
        switch health.state {
        case .unknown: serverStatus = .idle
        case .offline(let since): serverStatus = .unreachable(since: since)
        // Keyed on backup-only mode rather than on `isRegistered`: "pending" means "wallops are on
        // backup while the loop works", which is exactly `isBackupOnly`. A registration held from an
        // earlier Start keeps its heartbeat answering, so keying on `isRegistered` would show
        // "online" for a session whose every wallop is still going to backup.
        case .online: serverStatus = (isCapturing && isBackupOnly) ? .registrationPending : .online
        }
    }

    /// Mac: always. Discord: a one-shot that is never queued, and "up" only if "down" got through
    /// — so a Wi-Fi blip (server AND Discord unreachable) leaves nothing in the channel, while a
    /// real server outage leaves the matching pair. The "down" task is awaited by "up" rather than
    /// read as a flag, so a fast recovery cannot race the post that is still in flight.
    private func sendServerAlert(down: Bool, message: FSDMessage) {
        guard isCapturing, let channels else { return }
        if let mac = channels.mac { Task { try? await mac.forward(message) } }
        guard let oneShot = channels.discordOneShot else { return }
        let logger = self.logger
        if down {
            downAlert?.cancel()
            downAlert = Task {
                let ok = (try? await oneShot.forward(message)) != nil
                logger.log("[SERVER] Alert sent to Discord: \(ok ? "yes" : "no")")
                return ok
            }
        } else {
            let pending = downAlert
            downAlert = nil
            Task {
                guard let pending, await pending.value else { return }
                let ok = (try? await oneShot.forward(message)) != nil
                logger.log("[SERVER] Alert sent to Discord: \(ok ? "yes" : "no")")
            }
        }
    }

    /// Port of `MainWindow.btnTest_Click`, which the shipping Windows client never reached: the
    /// XAML wires 12 controls (`IComponentConnector.Connect` cases 1-12) and none of them is a test
    /// button, so the handler is dead code. Restored as a live diagnostic, because without it the
    /// only way to learn whether the server is reachable is to register and wait for a message.
    ///
    /// Windows builds a throwaway `ApiManager("asdf1234", "N98765")` for the check, so it needs no
    /// real credentials; this does not touch the registration token either. It does follow the
    /// test-server toggle, so it checks the server Start would actually use rather than a fixed one.
    public func testConnection() async -> (reachable: Bool, url: URL?) {
        let environment: ServerEnvironment = useTestServer ? .development : .production
        guard let url = try? ServerConfig.serverURL(for: environment) else {
            logger.log("[CONFIG-ERROR] Connection test could not resolve a server URL.")
            return (false, nil)
        }
        let reachable = await makeAPI(url).testConnection()
        logger.log("Connection test response: \(reachable ? "True" : "False") (\(url.absoluteString))")
        return (reachable, url)
    }

    // MARK: Stop / Deregister

    /// Port of `DWMBClient.Stop`: only meaningful while capturing; registration is kept.
    @discardableResult
    public func stop() -> Bool {
        guard api != nil else { return false }   // matches Windows: no log when there is no session
        guard isCapturing else {
            logger.log("Client was not capturing.  Nothing to stop.")
            return false
        }
        // `capture.stop()` blocks the MAIN ACTOR until the reader thread has joined: it sets
        // libpcap's breakloop flag and then busy-waits (`while !t.isFinished`). The flag is only
        // observed once `pcap_next_ex` returns, so the wait lasts up to the 2000 ms read timeout —
        // and can last longer on a quiet interface, because the buffer timeout is not guaranteed to
        // fire in the absence of matching traffic (`man pcap`, on the buffer-timeout caveat). The UI
        // stall is deliberate and reviewed: returning before the reader has joined would leave a
        // packet in flight that could still be ingested into the pipeline abandoned just below, and a
        // duplicate forward is a duplicate Discord DM. Correctness wins; do not reorder this teardown.
        capture?.stop()
        capture = nil
        // Torn down before the pipeline drain so the checker stops first; a lost/restored hop
        // already in flight is dropped by the isCapturing guard in the handlers below.
        watchdog?.stop()
        watchdog = nil
        noticeSender?.stop()
        noticeSender = nil
        // Backup and health are per session, like the watchdog: queued backup deliveries are
        // abandoned (stopping is a deliberate end of coverage) and the alert task with them.
        discardBackupChannels()
        resetServerHealth()
        isBackupOnly = false
        // Inputs are locked to protect a live registration; a backup-only Start (and the
        // `registrationLost` demotion) locks them without one. Leaving them locked here strands the
        // user: the fields stay disabled and Deregister — the only other way to unlock them — falls
        // past the backup-only branch onto `guard let api, isRegistered`, reporting a de-registration
        // failure for a registration that never existed.
        if !isRegistered { inputsLocked = false }
        // Fire-and-forget on purpose: `stop()` is synchronous and returns Bool, per Windows
        // semantics. The `Task` holds the last strong reference to the pipeline, so it stays alive
        // until its queue has drained; a start that follows immediately builds a *new* pipeline, and
        // the capture is already closed above, so the two can never both be fed the same packet.
        // Late status updates from the draining pipeline are dropped by the session check.
        if let pipeline { Task { await pipeline.finish() } }
        pipeline = nil
        isCapturing = false
        selectedDeviceName = nil
        stopHeartbeat()
        registrationRetry.cancel()
        lastRegistrationRejection = nil
        logger.log("FSD packet capture stopped.")
        return true
    }

    /// Port of `MainWindow.btnDeregister_Click` + `DWMBClient.Deregister`. Uses the typed
    /// registration code (not the server token), exactly like the Windows client.
    public func deregister() async -> Bool {
        if isBackupOnly && !isRegistered {
            // Capturing without a server registration: there is nothing to remove server-side, and
            // the "DM the bot with remove" failure would send the user chasing a ghost.
            //
            // `!isRegistered` is load-bearing. A registration held from an EARLIER Start — one that
            // registered and then failed to capture — is still live on the server when a later Start
            // finds the server down and enters backup-only mode. Taking this branch there would
            // report "nothing to remove" while leaving that registration in place, with no way for
            // the user to remove it. That state falls through to the normal path instead: `stop()`
            // (which clears `isBackupOnly`) and then `api.deregister` with the typed code.
            stop()
            inputsLocked = false
            logger.log("Client was capturing in backup-only mode; there is no server registration to remove.")
            return true
        }
        stop()
        guard let api, isRegistered else {
            logger.log("Client is not registered.  Cannot deregister.")
            return false
        }
        do {
            let ok = try await api.deregister(token: registrationCode)
            if ok {
                isRegistered = false
                stopHeartbeat()
                // The heartbeat that was driving the "Server:" line has just been stopped, and the
                // `stop()` above no-opped if this client never started capturing — so without this
                // the health it accumulated would outlive the registration it belonged to.
                resetServerHealth()
                inputsLocked = false
            }
            return ok
        } catch {
            logger.log("[CRASH] - An unexpected error occurred: \(error.localizedDescription)")
            logger.log("MAYDAY MAYDAY!  Something went wrong when deregistering!!!!")
            return false
        }
    }

    // MARK: Heartbeat

    private func startHeartbeat(api: DWMBAPI, token: String) {
        let interval = heartbeatInterval
        heartbeat.replace(with: Task { [weak self, logger] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                let result = await api.heartbeat(token: token)
                // The await above can park for the whole request timeout, so `stop()` may have run
                // (and reset the health monitor) while this beat was in flight. `heartbeatOutcome`
                // guards only on `isRegistered`, which `stop()` deliberately keeps, so without this
                // check a stale result would drive the fresh monitor `unknown -> offline`: an outage
                // logged after the capture stopped, a window reading "unreachable" while idle, and
                // the next Start's first success announced as a recovery.
                if Task.isCancelled { break }
                if result != .ok { logger.log(" -- Heartbeat failed.") }
                await MainActor.run { self?.heartbeatOutcome(result) }
            }
        })
    }

    private func stopHeartbeat() { heartbeat.cancel() }
}

/// Owns a background `Task` outside the main actor.
///
/// `ClientController` is `@MainActor`, and a `deinit` cannot touch main-actor-isolated mutable state,
/// so the handle cannot live in a `var` on the controller if `deinit` is to cancel it. Parking it in
/// an immutable `let` box that is safe to touch from anywhere solves that.
private final class TaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    /// Cancels whatever was running and installs `new` (`nil` to only cancel). The cancellation
    /// happens outside the lock: `Task.cancel()` can run cancellation handlers synchronously.
    func replace(with new: Task<Void, Never>?) {
        lock.lock()
        let previous = task
        task = new
        lock.unlock()
        previous?.cancel()
    }

    func cancel() { replace(with: nil) }
}
