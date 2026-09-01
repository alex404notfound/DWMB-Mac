import Foundation
import Testing
@testable import DWMBCore

/// One-shot latch used to park a `FakeAPI` call mid-flight. `wait` is bounded so a broken
/// expectation fails the test instead of hanging the suite (`timeout(1)` is not available here).
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOpen = false
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return _isOpen }
    func open() { lock.lock(); _isOpen = true; lock.unlock() }
    func wait(limit: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !isOpen && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

/// Boxed recorder for the `@Sendable` `makeAPI` closure: capturing a mutable local `var` in a
/// `@Sendable` closure warns today and is an error in the Swift 6 language mode.
final class URLLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _urls: [URL] = []
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }
    func append(_ url: URL) { lock.lock(); _urls.append(url); lock.unlock() }
}

/// Holds a `start()` result produced by a task the test deliberately never awaits.
final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Result<Void, DWMBError>?
    var value: Result<Void, DWMBError>? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ value: Result<Void, DWMBError>) { lock.lock(); _value = value; lock.unlock() }
}

/// Bounded poll of a main-actor condition, for state that a background task publishes back.
@MainActor
func waitUntil(_ limit: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

/// Every mutable field lives behind the one lock: the controller touches this double from the main
/// actor, the pipeline's consumer task and the heartbeat task touch it from other threads, and the
/// test body reads it from the main actor while both are running.
///
/// Locking lives in synchronous accessors throughout: `NSLock.lock`/`unlock` are unavailable
/// directly from an async context (a warning today, an error in the Swift 6 language mode).
final class FakeAPI: DWMBAPI, @unchecked Sendable {
    let serverURL: URL
    private let lock = NSLock()
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    private var _registerResult: Result<RegistrationResponse, DWMBError> =
        .success(RegistrationResponse(token: "srv", callsign: "BAW123", discordId: 7, discordName: "p"))
    private var _registerGate: Gate?
    private var _registerThrows: Error?
    private var _registerTokens: [String] = []
    private var _forwardError: DWMBError?
    private var _forwardGate: Gate?
    private var _entered = 0
    private var _forwarded: [FSDMessage] = []
    private var _forwardTokens: [String] = []
    private var _heartbeatResult = true
    private var _heartbeats = 0
    private var _heartbeatTokens: [String] = []
    private var _deregisterResult = true
    private var _deregisterError: DWMBError?
    private var _deregisteredWith: [String] = []

    // Injection points. Set before the call they affect.
    var registerResult: Result<RegistrationResponse, DWMBError> {
        get { locked { _registerResult } }
        set { locked { _registerResult = newValue } }
    }
    /// A failure that is NOT a `DWMBError`, for the generic `catch` in `start()`.
    var registerThrows: Error? {
        get { locked { _registerThrows } }
        set { locked { _registerThrows = newValue } }
    }
    /// Parks `register` so the test can observe the controller mid-registration.
    var registerGate: Gate? {
        get { locked { _registerGate } }
        set { locked { _registerGate = newValue } }
    }
    /// `forward` parks in the gate (if any), then records, then throws `forwardError` (if any).
    var forwardError: DWMBError? {
        get { locked { _forwardError } }
        set { locked { _forwardError = newValue } }
    }
    var forwardGate: Gate? {
        get { locked { _forwardGate } }
        set { locked { _forwardGate = newValue } }
    }
    var heartbeatResult: Bool {
        get { locked { _heartbeatResult } }
        set { locked { _heartbeatResult = newValue } }
    }
    var deregisterResult: Bool {
        get { locked { _deregisterResult } }
        set { locked { _deregisterResult = newValue } }
    }
    var deregisterError: DWMBError? {
        get { locked { _deregisterError } }
        set { locked { _deregisterError = newValue } }
    }

    // Recordings.
    var registerCalls: Int { locked { _registerTokens.count } }
    var registerTokens: [String] { locked { _registerTokens } }
    /// Calls that reached `forward` — counted before the gate, so it sees parked calls too.
    var forwardEntries: Int { locked { _entered } }
    /// Calls that got past the gate, whether or not they then threw.
    var forwarded: [FSDMessage] { locked { _forwarded } }
    var forwardTokens: [String] { locked { _forwardTokens } }
    var heartbeats: Int { locked { _heartbeats } }
    var heartbeatTokens: [String] { locked { _heartbeatTokens } }
    var deregisteredWith: [String] { locked { _deregisteredWith } }

    init(serverURL: URL) { self.serverURL = serverURL }

    private func noteRegister(_ token: String) -> Gate? {
        locked { _registerTokens.append(token); return _registerGate }
    }
    func register(token: String, callsign: String) async throws -> RegistrationResponse {
        if let gate = noteRegister(token) { await gate.wait() }
        if let error = registerThrows { throw error }
        return try registerResult.get()
    }

    private func noteEntry() -> Gate? { locked { _entered += 1; return _forwardGate } }
    private func noteForward(_ message: FSDMessage, _ token: String) -> DWMBError? {
        locked { _forwarded.append(message); _forwardTokens.append(token); return _forwardError }
    }
    func forward(_ message: FSDMessage, token: String) async throws {
        if let gate = noteEntry() { await gate.wait() }
        if let error = noteForward(message, token) { throw error }
    }

    func heartbeat(token: String) async -> Bool {
        locked { _heartbeats += 1; _heartbeatTokens.append(token); return _heartbeatResult }
    }

    func deregister(token: String) async throws -> Bool {
        let outcome: Result<Bool, DWMBError> = locked {
            _deregisteredWith.append(token)
            if let error = _deregisterError { return .failure(error) }
            return .success(_deregisterResult)
        }
        return try outcome.get()
    }

    private var _testResult = true
    private var _testCalls = 0
    var testResult: Bool {
        get { locked { _testResult } }
        set { locked { _testResult = newValue } }
    }
    var testCalls: Int { locked { _testCalls } }
    func testConnection() async -> Bool { locked { _testCalls += 1; return _testResult } }
}

final class FakeCapture: PacketCapturing, @unchecked Sendable {
    var started = false, stopped = false
    /// Counts every `start` attempt, throwing ones included — `started` cannot tell a second
    /// capture from the first.
    var startCalls = 0
    var startError: DWMBError?
    var onError: (@Sendable (String) -> Void)?
    /// Held so tests can push frames at whichever pipeline the controller most recently wired up.
    var onPacket: (@Sendable (Int32, [UInt8]) -> Void)?
    func start(onPacket: @escaping @Sendable (Int32, [UInt8]) -> Void,
               onError: @escaping @Sendable (String) -> Void) throws {
        startCalls += 1
        if let startError { throw startError }
        self.onError = onError
        self.onPacket = onPacket
        started = true
    }
    func stop() { stopped = true }

    /// Wraps an FSD payload in a real Ethernet/IPv4/TCP frame so the controller's decode path runs.
    func deliver(_ text: String) {
        onPacket?(PacketDecoder.dltEN10MB,
                  Frames.ethernet(type: 0x0800, Frames.ipv4(segment: Frames.tcp(payload: Array(text.utf8)))))
    }
}

struct FakeCaptureFactory: CaptureFactory {
    let devices: [CaptureDevice]
    let capture: FakeCapture
    /// nil by default so the adapter picker is reached. The protocol's default implementation reads
    /// the *real* machine's primary interface, which on the port's test Mac is "en0" — the same name
    /// these fakes use — so inheriting it would silently auto-select a fake device and make every
    /// picker test pass or fail depending on the host's network configuration.
    var primaryInterface: String? = nil
    func eligibleDevices() throws -> [CaptureDevice] { devices }
    func makeCapture(for device: CaptureDevice) -> PacketCapturing { capture }
    func primaryInterfaceName() -> String? { primaryInterface }
}

extension Result where Success == Void, Failure == DWMBError {
    /// nil on success; the error on failure (Result<Void, _> is not Equatable).
    var error: DWMBError? { if case .failure(let e) = self { return e }; return nil }
}

/// Serialized on purpose: every test here is main-actor isolated, so running them concurrently
/// interleaves them all on the one main actor, and several assert that something does *not* happen
/// during a quiet period. Serialising keeps those windows honest; the suite still runs in well
/// under a second.
@Suite(.serialized) @MainActor struct ClientControllerTests {
    let en0 = CaptureDevice(name: "en0", friendlyName: "Wi-Fi", description: nil, addresses: ["10.0.0.2"], isLoopback: false)
    let en1 = CaptureDevice(name: "en1", friendlyName: "Ethernet", description: nil, addresses: ["10.0.0.3"], isLoopback: false)

    /// Each controller logs to its own temp file; every test deletes it in a `defer`, matching the
    /// pattern MessagePipelineTests established. Watchdog/notice intervals default to the real
    /// (long) values so the watchdog is inert in every test that is not about it.
    func make(devices: [CaptureDevice], api: FakeAPI, capture: FakeCapture = FakeCapture(),
              primaryInterface: String? = nil,
              watchdogThreshold: Duration = .seconds(30),
              watchdogCheckInterval: Duration = .seconds(5),
              noticeRetryInterval: Duration = .seconds(30)) -> ClientController {
        let logger = DWMBLogger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-ctl-\(UUID().uuidString).txt"))
        let c = ClientController(logger: logger, makeAPI: { _ in api },
                                 captureFactory: FakeCaptureFactory(devices: devices, capture: capture,
                                                                    primaryInterface: primaryInterface),
                                 heartbeatInterval: .milliseconds(20),
                                 watchdogThreshold: watchdogThreshold,
                                 watchdogCheckInterval: watchdogCheckInterval,
                                 noticeRetryInterval: noticeRetryInterval)
        c.callsign = "BAW123"; c.registrationCode = "code1"
        return c
    }

    func removeLog(_ c: ClientController) { try? FileManager.default.removeItem(at: c.logger.fileURL) }
    func readLog(_ c: ClientController) throws -> String { try String(contentsOf: c.logger.fileURL, encoding: .utf8) }

    /// `btnTest_Click` was dead code in the Windows client — no XAML control is bound to it. Wired
    /// up here, so it needs coverage the original never had.
    @Test func testConnectionChecksTheSelectedServerWithoutRegistering() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }

        var result = await c.testConnection()
        #expect(result.reachable)
        #expect(result.url?.absoluteString == "https://api.dontwallopmebro.com")
        #expect(api.testCalls == 1)
        // The whole point of the diagnostic: it must not register, capture or lock the UI.
        #expect(api.registerTokens.isEmpty)
        #expect(!c.isRegistered && !c.isCapturing && !c.inputsLocked)

        // Follows the test-server toggle, so it checks the server Start would actually use.
        c.useTestServer = true
        api.testResult = false
        result = await c.testConnection()
        #expect(!result.reachable)
        #expect(result.url?.absoluteString == "https://devapi.dontwallopmebro.com")

        let log = try readLog(c)
        #expect(log.contains("Connection test response: True (https://api.dontwallopmebro.com)"))
        #expect(log.contains("Connection test response: False (https://devapi.dontwallopmebro.com)"))
    }

    /// The user asked not to be shown the adapter picker. When the host's own default route runs
    /// over one of the candidates, that adapter is chosen silently and no request is ever published.
    @Test func severalAdaptersDoNotAskWhenOneCarriesTheDefaultRoute() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let capture = FakeCapture()
        let c = make(devices: [en0, en1], api: api, capture: capture, primaryInterface: "en1")
        defer { removeLog(c) }
        let outcome = await c.start()
        #expect(outcome.error == nil)
        #expect(c.deviceRequest == nil, "the picker must not be shown when the primary adapter is a candidate")
        #expect(c.isCapturing)
        #expect(c.selectedDeviceName == "Ethernet")
        let log = try readLog(c)
        #expect(log.contains("[CAPTURE] Auto-selected the primary network adapter: Ethernet  —  en1  (10.0.0.3)"))
        c.stop()
        #expect(c.selectedDeviceName == nil, "a stopped capture must not keep naming an adapter")
    }

    /// The picker is kept, not dead: it still runs when the primary interface is not among the
    /// candidates (no default route, or a route over something libpcap did not offer us).
    @Test func thePickerStillAppearsWhenNoCandidateCarriesTheDefaultRoute() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let c = make(devices: [en0, en1], api: api, primaryInterface: "utun4")
        defer { removeLog(c) }
        // Same polled `OutcomeBox` shape as `multipleAdaptersAskTheUIAndHonourCancel`, and for the
        // same reason: if the request is never published, `choose` is a no-op on a nil optional and
        // awaiting the start task would park on a continuation nothing resumes.
        let started = OutcomeBox()
        let starting = Task { @MainActor in started.set(await c.start()) }
        defer { starting.cancel() }
        #expect(await waitUntil { c.deviceRequest != nil })
        #expect(c.deviceRequest?.devices == [en0, en1])
        c.deviceRequest?.choose(en1)
        #expect(await waitUntil { started.value != nil })
        #expect(try #require(started.value).error == nil)
        #expect(c.selectedDeviceName == "Ethernet")
    }

    /// A failed *re*-registration must not erase a registration we still hold. Without this, the
    /// sequence below is a dead end needing an app restart: inputs stay locked (the deliberate
    /// spec divergence) while `deregister()` refuses on `isRegistered`, and the registration is
    /// still live server-side with its heartbeat ticking.
    @Test func aFailedReRegistrationKeepsTheRegistrationWeAlreadyHold() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let c = make(devices: [], api: api)          // zero adapters: register succeeds, capture does not
        defer { removeLog(c) }

        c.callsign = "BAW123"; c.registrationCode = "code1"
        #expect(await c.start().error == .noAdapter)
        #expect(c.isRegistered && c.inputsLocked && !c.isCapturing)

        // The user fixes nothing and presses Start again; this registration fails.
        api.registerResult = .failure(.registrationFailed(detail: "code already consumed"))
        #expect(await c.start().error == .registrationFailed(detail: "code already consumed"))

        // Still registered, so the way out is still open.
        #expect(c.isRegistered && c.inputsLocked)
        #expect(await c.deregister() == true)
        #expect(!c.isRegistered && !c.inputsLocked)
        #expect(api.deregisteredWith == ["code1"])
    }

    /// A benign double-press must not surface a crash-flavoured "Unexpected error" to the UI.
    @Test func aRefusedStartReportsABenignError() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        c.callsign = "BAW123"; c.registrationCode = "code1"
        #expect(await c.start().error == nil)

        let refused = await c.start()
        #expect(refused.error == .alreadyRunning)
        let text = refused.error?.errorDescription ?? ""
        #expect(text == "The client is already starting or capturing.")
        let mentionsCrash = text.contains("Unexpected error")
        #expect(mentionsCrash == false)
    }

    @Test func startRegistersCapturesAndLocksInputs() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }
        let r = await c.start()
        #expect(r.error == nil)
        #expect(c.isRegistered && c.isCapturing && c.inputsLocked && capture.started)
        #expect(!c.isStarting)                      // the `registering` state ends with start()
        // The brief asserted `>= 2` after a fixed 80 ms sleep. Measured on this machine (with a
        // standalone probe, so the cause is the platform and not this code), a 20 ms `Task.sleep`
        // loop completes only 1-2 iterations per 80 ms even with `tolerance: .zero`, so wait for the
        // ticks to arrive instead of assuming the nominal cadence is honoured.
        #expect(await waitUntil { api.heartbeats >= 2 })
        #expect(c.stop() == true)
        #expect(!c.isCapturing && c.isRegistered && capture.stopped)
        // Read on the main actor with no suspension after `stop()`, so the cancelled heartbeat task
        // cannot tick in between. The quiet period is ~15 nominal intervals for the same reason.
        let before = api.heartbeats
        try await Task.sleep(for: .milliseconds(300))
        #expect(api.heartbeats == before)          // heartbeat stops with capture (Windows semantics)
        #expect(c.stop() == false)
    }

    @Test func invalidCallsignFailsBeforeRegistering() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        c.callsign = "BAW 123"
        #expect(await c.start().error == .invalidCallsign)
        #expect(!c.isRegistered && !c.isStarting)
        #expect(api.registerCalls == 0)
    }

    @Test func registrationFailureIsReported() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.registerResult = .failure(.registrationFailed(detail: "Target=x; HTTP=401"))
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == .registrationFailed(detail: "Target=x; HTTP=401"))
        // Registration failed, so nothing is registered and nothing locks.
        #expect(!c.isRegistered && !c.inputsLocked)
    }

    /// Registration succeeded, capture did not. The client IS registered server-side, so the inputs
    /// must be locked — see the divergence comment on `inputsLocked` in `ClientController.start()`.
    @Test func noAdapterFailsAfterRegistration() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == .noAdapter)
        #expect(c.isRegistered && !c.isCapturing)
        #expect(c.inputsLocked)
    }

    /// Uses a polled `OutcomeBox` rather than `async let`: if `deviceRequest` is never published the
    /// `choose` below is a no-op on a nil optional, and awaiting the start task would then park on a
    /// never-resumed `CheckedContinuation` — hanging the serialized suite instead of failing it.
    /// `.timeLimit` cannot rescue that (a task parked on a continuation is not cancellable).
    @Test func multipleAdaptersAskTheUIAndHonourCancel() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0, en1], api: api, capture: capture)
        defer { removeLog(c) }

        let cancelled = OutcomeBox()
        let cancelling = Task { @MainActor in cancelled.set(await c.start()) }
        defer { cancelling.cancel() }
        #expect(await waitUntil { c.deviceRequest != nil })
        #expect(c.deviceRequest?.devices == [en0, en1])
        c.deviceRequest?.choose(nil)
        #expect(await waitUntil { cancelled.value != nil })
        #expect(try #require(cancelled.value).error == .adapterSelectionCancelled)
        #expect(c.deviceRequest == nil && !c.isCapturing && !capture.started)

        let started = OutcomeBox()
        let starting = Task { @MainActor in started.set(await c.start()) }
        defer { starting.cancel() }
        #expect(await waitUntil { c.deviceRequest != nil })
        c.deviceRequest?.choose(en1)
        #expect(await waitUntil { started.value != nil })
        #expect(try #require(started.value).error == nil)
        #expect(c.isCapturing && capture.started)
        _ = c.stop()
    }

    /// The UI can drop a pending request without ever calling `choose` — a sheet swiped away, or
    /// `deviceRequest` set back to nil. That must resume `start()` as a cancellation instead of
    /// leaving it suspended forever.
    ///
    /// Deliberately does not `await` the start task: the regression this guards against is a
    /// *hang*, and a task parked on a never-resumed `CheckedContinuation` cannot be cancelled, so
    /// neither `async let` nor `.timeLimit` can rescue it (verified — a `.timeLimit(.minutes(1))`
    /// version of this test hung indefinitely against the unguarded implementation). Polling a box
    /// the task fills in turns that hang into an ordinary bounded failure.
    @Test func droppingTheDeviceRequestWithoutChoosingCancelsTheStart() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0, en1], api: api, capture: capture)
        defer { removeLog(c) }
        let outcome = OutcomeBox()
        let running = Task { @MainActor in outcome.set(await c.start()) }
        defer { running.cancel() }

        #expect(await waitUntil { c.deviceRequest != nil })
        c.deviceRequest = nil                       // dismissed without a choice
        #expect(await waitUntil { outcome.value != nil })
        #expect(try #require(outcome.value).error == .adapterSelectionCancelled)
        #expect(!c.isCapturing && !capture.started)
    }

    @Test func captureStartErrorSurfaces() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture(); capture.startError = .capture("(cannot open BPF device) /dev/bpf0: Permission denied")
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }
        #expect(await c.start().error == .capture("(cannot open BPF device) /dev/bpf0: Permission denied"))
        #expect(!c.isCapturing)
        #expect(c.isRegistered && c.inputsLocked)   // registered server-side: inputs stay locked
        let log = try readLog(c)
        #expect(log.contains("[CRASH] - Failed to start capture: (cannot open BPF device) /dev/bpf0: Permission denied"))
        // The device line is logged only once the device is actually open, as on Windows, where an
        // `Open` failure never reaches the log call at DWMBClient.cs:319.
        #expect(!log.contains("Starting FSD packet capture on device:"))
    }

    @Test func captureReadErrorMarksNotCapturingAndLogs() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }
        _ = await c.start()
        #expect(c.isCapturing)
        capture.onError?("The interface disappeared")
        // Bounded wait rather than a fixed sleep. `captureFailed` logs before it calls `stop()`, so
        // once the flag has flipped the log line is already on disk.
        #expect(await waitUntil { !c.isCapturing })
        #expect(c.isRegistered)
        let log = try readLog(c)
        #expect(log.contains("[CAPTURE-ERROR] Capture stopped unexpectedly: The interface disappeared"))
    }

    @Test func deregisterStopsUsesTypedCodeAndUnlocks() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }
        _ = await c.start()
        #expect(await c.deregister() == true)
        #expect(api.deregisteredWith == ["code1"])
        #expect(!c.isRegistered && !c.isCapturing && !c.inputsLocked && capture.stopped)
        #expect(await c.deregister() == false)      // not registered any more
    }

    @Test func useTestServerSelectsDevelopmentURL() async {
        let seen = URLLog()
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let logger = DWMBLogger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("dwmb-ctl-\(UUID().uuidString).txt"))
        defer { try? FileManager.default.removeItem(at: logger.fileURL) }
        let c = ClientController(logger: logger, makeAPI: { url in seen.append(url); return api },
                                 captureFactory: FakeCaptureFactory(devices: [en0], capture: FakeCapture()))
        c.callsign = "BAW123"; c.registrationCode = "x"; c.useTestServer = true
        _ = await c.start()
        #expect(seen.urls.map(\.absoluteString) == ["https://devapi.dontwallopmebro.com"])
        _ = c.stop()
    }

    /// A fresh `MessagePipeline` per Start is what stands in for the Windows client's per-packet
    /// re-read of `callsign` under `stateLock` and its `ResetForwardStatus()` at capture start.
    /// This test fails if a pipeline is ever carried across a Stop/Start cycle.
    @Test func eachStartGetsAFreshPipelineWithResetStatusAndTheCurrentCallsign() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.forwardError = .api("[Message forwarding error] nope")
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver("#TMEGLL_TWR:BAW123:first\r\n")
        #expect(await waitUntil { c.forwardStatus.failures == 1 })
        #expect(c.forwardStatus.lastError == "[Message forwarding error] nope")
        #expect(c.stop() == true)

        // Second session: forwarding healthy again, and the user retyped a different callsign.
        api.forwardError = nil
        c.callsign = "DLH1"
        #expect(await c.start().error == nil)
        #expect(c.forwardStatus == ForwardStatus())     // ResetForwardStatus() at capture start

        capture.deliver("#TMEGLL_TWR:BAW123:stale\r\n#TMEGLL_TWR:DLH1:fresh\r\n")
        #expect(await waitUntil { api.forwarded.count == 2 })
        // A reused pipeline would still be matching on BAW123 and forward "stale" instead.
        #expect(api.forwarded.map(\.message) == ["first", "fresh"])
        #expect(c.forwardStatus == ForwardStatus())
        _ = c.stop()
    }

    /// `stop()` returns before the pipeline queue drains (it is synchronous and returns Bool, per
    /// Windows semantics). Two things must hold: the fire-and-forget `Task` keeps the abandoned
    /// pipeline alive until it has drained, and its late status updates must not overwrite the
    /// status the *next* session already reset to zero.
    @Test func aDrainingPipelineFinishesItsQueueAndCannotClobberTheNextSession() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let gate = Gate()
        api.forwardGate = gate
        api.forwardError = .api("late failure")
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver("#TMEGLL_TWR:BAW123:one\r\n#TMEGLL_TWR:BAW123:two\r\n")
        #expect(await waitUntil { api.forwardEntries >= 1 })   // "one" is parked in the gate

        // A SECOND payload, so an element is left sitting UNDEQUEUED in the pipeline's stream while
        // its consumer is parked. Without this the drain half of the test is vacuous: both messages
        // of a single payload ride one `process()` frame, and that frame holds a strong `self`, so it
        // runs to completion even when nothing else retains the pipeline. Only a queued-but-not-yet-
        // dequeued element can prove that `stop()`'s `Task { await pipeline.finish() }` is what keeps
        // the abandoned pipeline alive — delete that Task and "three" is silently lost.
        capture.deliver("#TMEGLL_TWR:BAW123:three\r\n")

        #expect(c.stop() == true)
        #expect(api.forwarded.isEmpty)                         // stop() did not wait for the drain

        // The new session rebinds `capture.onPacket` to a new pipeline, dropping the last reference
        // the fake held to the old one; from here only stop()'s Task keeps it alive.
        #expect(await c.start().error == nil)
        #expect(c.forwardStatus == ForwardStatus())

        gate.open()
        #expect(await waitUntil { api.forwarded.count == 3 })   // the abandoned pipeline drained all
        #expect(api.forwarded.map(\.message) == ["one", "two", "three"])
        try await Task.sleep(for: .milliseconds(50))            // let any stale main-actor hop land
        #expect(c.forwardStatus == ForwardStatus())
        _ = c.stop()
    }

    // MARK: Re-entrancy / the unstoppable capture

    /// Nothing observable changed between entering `start()` and finishing it, so a Start button
    /// stayed enabled for the whole round-trip and a second press ran a second `start()` underneath
    /// the first. It must be refused outright: re-registering, bumping `session` and building a
    /// second pipeline behind the live one is how the first session becomes unstoppable.
    @Test func aSecondStartWhileCapturingIsRefused() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        #expect(api.registerCalls == 1 && capture.startCalls == 1)

        #expect(await c.start().error != nil)       // reported as the no-op it was, not as success
        #expect(api.registerCalls == 1)             // did not re-register
        #expect(capture.startCalls == 1)            // did not build a second capture
        #expect(c.isCapturing && c.isRegistered && c.inputsLocked)

        #expect(c.stop() == true)                   // and the first session is still stoppable
        #expect(capture.stopped && !c.isCapturing)
        #expect(try readLog(c).contains("Client is already starting or capturing.  Nothing to start."))
    }

    /// The invariant: **after any failed `start()`, either no capture is running, or `stop()` can
    /// still stop it.** Two defences hold it and this test passes with either one in place — the
    /// re-entrancy guard above, and the rule that a failed start never clears `isCapturing` while an
    /// earlier session's capture is still open. With both removed, `stop()` short-circuits on
    /// `guard isCapturing`, and C1's reader thread plus its pipeline keep forwarding to the server
    /// forever while the UI shows a clean idle status.
    @Test func aFailedStartNeverStrandsALiveCapture() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        #expect(c.isCapturing)

        // The adapter goes away underneath a second Start.
        capture.startError = .capture("(cannot open BPF device) /dev/bpf0: Permission denied")
        #expect(await c.start().error != nil)

        #expect(c.stop() == true)                   // the live session is still reachable
        #expect(capture.stopped)
        #expect(!c.isCapturing)
    }

    /// The `registering` state the spec names and the controller previously never exposed. Task 11's
    /// Start button binds to it, and it is what refuses a second press during the round-trip.
    @Test func theRegisteringStateIsObservableWhileRegisterIsInFlight() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let gate = Gate()
        api.registerGate = gate
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }
        #expect(!c.isStarting)

        let outcome = OutcomeBox()
        let running = Task { @MainActor in outcome.set(await c.start()) }
        defer { running.cancel() }

        #expect(await waitUntil { c.isStarting })                  // registering...
        #expect(!c.isRegistered && !c.isCapturing && !c.inputsLocked)
        #expect(await waitUntil { api.registerCalls == 1 })

        #expect(await c.start().error != nil)                      // Start pressed again mid-flight
        #expect(api.registerCalls == 1)                            // no second registration

        gate.open()
        #expect(await waitUntil { outcome.value != nil })
        #expect(try #require(outcome.value).error == nil)
        #expect(!c.isStarting && c.isCapturing)
        _ = c.stop()
    }

    // MARK: Tokens, status ordering, session guards, lifetime

    /// Three call sites, two tokens: the SERVER-returned token forwards and beats (ApiManager
    /// overwrites `Token` from the registration response and uses it in `ForwardMessage` and
    /// `SendHeartbeat`), while the TYPED registration code registers and deregisters
    /// (MainWindow passes `txtRegCode.Text` to `Deregister`). Swapping either way leaves every other
    /// test in this suite green.
    @Test func theServerTokenForwardsAndBeatsWhileTheTypedCodeDeregisters() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)   // typed code "code1", server token "srv"
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver("#TMEGLL_TWR:BAW123:one\r\n")
        #expect(await waitUntil { api.forwarded.count == 1 })
        #expect(await waitUntil { api.heartbeats >= 1 })
        #expect(await c.deregister() == true)

        #expect(api.registerTokens == ["code1"])
        #expect(api.forwardTokens == ["srv"])
        #expect(!api.heartbeatTokens.isEmpty)
        #expect(api.heartbeatTokens.allSatisfy { $0 == "srv" })
        #expect(api.deregisteredWith == ["code1"])
    }

    /// Each status snapshot reaches the main actor on its own `Task`, and independent tasks have no
    /// ordering guarantee, so snapshot N+1 can be applied before snapshot N. Applying the older one
    /// would leave the UI permanently showing a LOWER failure count than actually occurred.
    @Test func outOfOrderForwardStatusSnapshotsNeverRegress() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == nil)

        var second = ForwardStatus(); second.failures = 2; second.lastError = "second"; second.lastErrorDate = Date()
        var first = ForwardStatus(); first.failures = 1; first.lastError = "first"; first.lastErrorDate = Date()

        c.applyForwardStatus(second, session: c.session)
        #expect(c.forwardStatus.failures == 2 && c.forwardStatus.lastError == "second")
        c.applyForwardStatus(first, session: c.session)      // the overtaken snapshot lands late
        #expect(c.forwardStatus.failures == 2 && c.forwardStatus.lastError == "second")

        // A superseded session is still ignored outright, however high its count.
        var abandoned = ForwardStatus(); abandoned.failures = 9; abandoned.lastError = "abandoned"
        c.applyForwardStatus(abandoned, session: c.session - 1)
        #expect(c.forwardStatus.failures == 2 && c.forwardStatus.lastError == "second")
        _ = c.stop()
    }

    /// A superseded capture's reader thread dies asynchronously, long after we replaced it. That
    /// must neither be logged as the live capture failing nor tear the live capture down.
    @Test func aSupersededCapturesReadErrorIsIgnored() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        let staleOnError = capture.onError            // belongs to session 1
        #expect(c.stop() == true)
        #expect(await c.start().error == nil)         // session 2 is the live one now
        #expect(c.isCapturing)

        staleOnError?("the old adapter disappeared")
        try await Task.sleep(for: .milliseconds(50))  // let the main-actor hop land

        #expect(c.isCapturing)                        // the LIVE capture was not torn down
        #expect(!(try readLog(c)).contains("[CAPTURE-ERROR] Capture stopped unexpectedly: the old adapter disappeared"))
        _ = c.stop()
    }

    /// Nothing cancelled the heartbeat when the controller went away, so every controller dropped
    /// without `stop()` left an immortal loop beating against the server for the life of the process.
    @Test func theHeartbeatDiesWithTheController() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        var c: ClientController? = make(devices: [en0], api: api, capture: capture)
        let logURL = c!.logger.fileURL
        defer { try? FileManager.default.removeItem(at: logURL) }

        #expect(await c!.start().error == nil)
        #expect(await waitUntil { api.heartbeats >= 1 })

        c = nil                                        // dropped WITHOUT stop(): only deinit can cancel
        try await Task.sleep(for: .milliseconds(50))   // let a tick already in flight land
        let after = api.heartbeats
        try await Task.sleep(for: .milliseconds(300))  // ~15 nominal 20 ms intervals
        #expect(api.heartbeats == after)
    }

    @Test func aFailedHeartbeatIsLogged() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.heartbeatResult = false
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == nil)
        #expect(await waitUntil { api.heartbeats >= 1 })
        #expect(await waitUntil { ((try? readLog(c)) ?? "").contains(" -- Heartbeat failed.") })
        _ = c.stop()
    }

    // MARK: Deregister and stop failure paths

    /// The server refused. Windows tells the user to DM the bot; the client stays registered, so the
    /// inputs must stay locked.
    @Test func deregisterReportsAServerRefusalAndStaysRegistered() async {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.deregisterResult = false
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == nil)
        #expect(await c.deregister() == false)
        #expect(api.deregisteredWith == ["code1"])
        #expect(c.isRegistered && c.inputsLocked && !c.isCapturing)
    }

    @Test func deregisterWithoutARegistrationLogsAndFails() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.deregister() == false)
        #expect(api.deregisteredWith.isEmpty)
        #expect(try readLog(c).contains("Client is not registered.  Cannot deregister."))
    }

    @Test func aThrowingDeregisterIsLoggedAsMayday() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.deregisterError = .api("connection reset")
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == nil)
        #expect(await c.deregister() == false)
        #expect(c.isRegistered)                     // the server never confirmed
        let log = try readLog(c)
        #expect(log.contains("[CRASH] - An unexpected error occurred:"))
        #expect(log.contains("MAYDAY MAYDAY!  Something went wrong when deregistering!!!!"))
    }

    /// `stop()` has two false returns and they are deliberately asymmetric, matching Windows
    /// (DWMBClient.cs:234-264): with no session at all it returns false and logs NOTHING (the outer
    /// `if (am != null)` never reaches the logger); registered but not capturing, it logs. Pinned so
    /// nobody "tidies" one into the other.
    @Test func stopIsSilentWithoutASessionButLogsWhenNotCapturing() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }

        #expect(c.stop() == false)
        #expect((try? readLog(c)) == nil)           // nothing logged at all: the file does not exist

        #expect(await c.start().error == nil)
        #expect(c.stop() == true)
        #expect(c.stop() == false)
        let log = try readLog(c)
        #expect(log.contains("Client was not capturing.  Nothing to stop."))
        #expect(log.contains("FSD packet capture stopped."))
    }

    /// The user stopped between the reader thread dying and its error hop landing on the main actor.
    /// The death still belongs to the live session, so it is logged — but `stop()` must not run a
    /// second time and tell the user they were "not capturing" for something they never did.
    @Test func aReadErrorAfterTheUserStoppedDoesNotReEnterStop() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = make(devices: [en0], api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        let onError = capture.onError
        #expect(c.stop() == true)

        onError?("The interface disappeared")
        // Bounded wait, not a fixed sleep: a positive log assertion behind `sleep` is a red test on
        // a loaded machine. Matches the `waitUntil` used by every other cross-actor wait here.
        #expect(await waitUntil { (try? readLog(c))?.contains("[CAPTURE-ERROR] Capture stopped unexpectedly: The interface disappeared") == true })

        let log = try readLog(c)
        #expect(log.contains("[CAPTURE-ERROR] Capture stopped unexpectedly: The interface disappeared"))
        #expect(!log.contains("Client was not capturing.  Nothing to stop."))
        #expect(!c.isCapturing && c.isRegistered)
    }

    /// The generic `catch` in `start()` logs the message, not the raw error value — matching Windows
    /// (`ex.Message`, DWMBClient.cs:130) and the sibling handler beside it. Pinned with the trailing
    /// newline, because `\(error)` on an NSError also *contains* the description: only the whole
    /// line tells the two apart.
    @Test func anUnexpectedStartFailureLogsTheMessageNotTheRawError() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.registerThrows = NSError(domain: "DWMBTest", code: 7,
                                     userInfo: [NSLocalizedDescriptionKey: "the socket went away"])
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == .unexpected("the socket went away"))
        #expect(!c.isRegistered && !c.isCapturing && !c.inputsLocked)
        #expect(try readLog(c).contains("[CRASH] - An unexpected error occurred: the socket went away\n"))
    }

    /// The spec requires log strings identical to the Windows client's where they exist. This pins a
    /// whole start/stop cycle's worth of them, in order, so a reworded line fails somewhere.
    @Test func aStartStopCycleLogsTheWindowsStrings() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://api.dontwallopmebro.com")!)
        let c = make(devices: [en0], api: api)
        defer { removeLog(c) }
        #expect(await c.start().error == nil)
        #expect(c.stop() == true)

        let log = try readLog(c)
        let expected = ["Starting DWMBClient MainApp",
                        "Client was started with the following arguments: BAW123 code1",
                        "[INFO] Server configured (Production): https://api.dontwallopmebro.com",
                        "Starting FSD packet capture on device: Wi-Fi",
                        "FSD packet capture started (background).",
                        "FSD packet capture stopped."]
        var cursor = log.startIndex
        for line in expected {
            guard let found = log.range(of: line, range: cursor..<log.endIndex) else {
                Issue.record("missing (or out of order) log line: \(line)")
                continue
            }
            cursor = found.upperBound
        }
    }

    // MARK: Connection-loss notification

    /// A shortened watchdog for the tests that are about it: 80 ms threshold, 10 ms checks.
    func makeWatched(api: FakeAPI, capture: FakeCapture) -> ClientController {
        make(devices: [en0], api: api, capture: capture,
             watchdogThreshold: .milliseconds(80), watchdogCheckInterval: .milliseconds(10),
             noticeRetryInterval: .milliseconds(10))
    }

    let positionLine = "@N:BAW123:1200:1:51.4775:-0.4614:100:0:4261412864:20\r\n"

    /// The headline feature: silence after traffic logs the loss and DMs it via the server,
    /// with sender DWMB, the session token, and the last-seen timestamp in the body.
    @Test func silenceAfterTrafficLogsAndDMsTheLoss() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = makeWatched(api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver(positionLine)                       // traffic, but nothing forwardable
        #expect(await waitUntil { api.forwarded.count == 1 })

        let notice = api.forwarded[0]
        #expect(notice.sender == "DWMB")
        #expect(notice.recipient == "BAW123")
        #expect(notice.message.hasPrefix("VATSIM connection lost — no FSD traffic since "))
        #expect(notice.message.contains(DWMBLogger.timestamp(notice.timestamp)))
        #expect(api.forwardTokens.last == "srv")            // notices ride the server token
        #expect(c.forwardStatus == ForwardStatus())         // and never touch wallop health
        #expect(try readLog(c).contains("[FSD] VATSIM connection lost — no FSD traffic since "))
        _ = c.stop()
    }

    @Test func trafficResumingLogsAndDMsTheRestoration() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = makeWatched(api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver(positionLine)
        #expect(await waitUntil { api.forwarded.count == 1 })   // lost

        capture.deliver(positionLine)                           // the connection comes back
        #expect(await waitUntil { api.forwarded.count == 2 })
        let notice = api.forwarded[1]
        #expect(notice.sender == "DWMB")
        #expect(notice.recipient == "BAW123")
        #expect(notice.message.hasPrefix("VATSIM connection restored at "))
        #expect(notice.message.contains(DWMBLogger.timestamp(notice.timestamp)))
        #expect(try readLog(c).contains("[FSD] VATSIM connection restored."))
        _ = c.stop()
    }

    /// The Wi-Fi-death case end to end: the notice cannot be forwarded either, retries without
    /// ever touching forwardStatus, and lands when the network returns.
    @Test func anUndeliverableNoticeRetriesWithoutTouchingForwardStatus() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        api.forwardError = .api("[Message forwarding error] offline")
        let capture = FakeCapture()
        let c = makeWatched(api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver(positionLine)
        #expect(await waitUntil { api.forwardEntries >= 3 })    // attempt + retries in flight
        #expect(c.forwardStatus == ForwardStatus(), "notice failures must not show as wallop failures")

        api.forwardError = nil                                  // the network returns
        // FakeAPI.forwarded records every attempt that gets past the gate, failures included (see
        // its doc comment) — with retries already in flight its count cannot fall back to a fixed
        // number, so the log's one-shot "delivered" line is the unambiguous completion signal.
        #expect(await waitUntil { (try? readLog(c))?.contains("[FSD] Connection notice delivered.") == true })
        #expect(api.forwarded.last?.message.hasPrefix("VATSIM connection lost — no FSD traffic since ") == true)
        #expect(c.forwardStatus == ForwardStatus())
        let log = try readLog(c)
        #expect(log.occurrences(of: "[FSD] Could not deliver connection notice yet (network down?) — will retry.") == 1)
        #expect(log.occurrences(of: "[FSD] Connection notice delivered.") == 1)
        _ = c.stop()
    }

    /// Stop before the threshold elapses: the watchdog dies with the session, and the isCapturing
    /// guard would drop any callback that had already hopped.
    @Test func stopTearsTheWatchdogDownWithTheCapture() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = makeWatched(api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        capture.deliver(positionLine)
        #expect(c.stop() == true)                               // well before the 80 ms threshold
        try await Task.sleep(for: .milliseconds(300))
        #expect(api.forwarded.isEmpty)
        #expect(!(try readLog(c)).contains("[FSD] VATSIM connection lost"))
    }

    /// Capturing without ever seeing VATSIM traffic stays quiet forever — the idle state.
    @Test func capturingWithoutVatsimTrafficRaisesNothing() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let capture = FakeCapture()
        let c = makeWatched(api: api, capture: capture)
        defer { removeLog(c) }

        #expect(await c.start().error == nil)
        try await Task.sleep(for: .milliseconds(300))           // ~4 thresholds of no traffic at all
        #expect(api.forwarded.isEmpty)
        #expect(!(try readLog(c)).contains("[FSD]"))
        _ = c.stop()
    }

    /// `connectionLost`/`connectionRestored` are `func`, not `private`, precisely so this can call
    /// them directly — the real watchdog only ever calls in on the session it was built for, so
    /// nothing else exercises the guards. A stale hop landing after `stop()`, or after a `stop()`
    /// immediately followed by a new `start()`, must not log or DM under a superseded or dead session.
    @Test func connectionLostAndRestoredIgnoreASupersededOrStoppedSession() async throws {
        let api = FakeAPI(serverURL: URL(string: "https://x")!)
        let c = make(devices: [en0], api: api)              // inert watchdog: it never fires on its own
        defer { removeLog(c) }
        #expect(await c.start().error == nil)

        // (a)/(b) a superseded session: the session guard drops both, before `isCapturing` is even
        // checked. `session - 1` is only a real prior session once a start has bumped it past zero.
        c.connectionLost(since: Date(), session: c.session - 1)
        #expect(api.forwarded.isEmpty)
        #expect(!(try readLog(c)).contains("[FSD]"))
        c.connectionRestored(at: Date(), session: c.session - 1)
        #expect(api.forwarded.isEmpty)
        #expect(!(try readLog(c)).contains("[FSD]"))

        // (c) the CURRENT session, but no longer capturing: `stop()` does not bump `session`, so
        // this reaches the `isCapturing` half of the guard instead. `stop()` also nils out
        // `noticeSender`, so this stays crash-free only because the guard returns before the
        // handler ever touches it.
        _ = c.stop()
        c.connectionLost(since: Date(), session: c.session)
        #expect(api.forwarded.isEmpty)
        #expect(!(try readLog(c)).contains("[FSD]"))
    }
}
