import AppKit
import SwiftUI
import DWMBCore

/// Every alert this window can raise. SwiftUI presents **one** alert per view: stacking two
/// `.alert` modifiers silently drops one of them depending on order, so all of them travel through
/// a single piece of state and a single modifier.
///
/// `title` is the Windows `MessageBox.Show(text, caption)` caption and `body` is its text — on
/// macOS the caption becomes the alert's bold headline and the text its informative message.
private enum AppAlert {
    case message(title: String, body: String)
    /// The macOS stand-in for `MainWindow.CheckNpcapInstalled`'s "DWMB - Npcap Not Found" prompt:
    /// here the missing piece is read access to `/dev/bpf*`, not a driver.
    case captureAccessNeeded(detail: String)

    var title: String {
        switch self {
        case .message(let title, _): return title
        case .captureAccessNeeded: return "DWMB - Capture Access Needed"
        }
    }

    var body: String {
        switch self {
        case .message(_, let body): return body
        case .captureAccessNeeded(let detail): return BPFAccess.missingAccessMessage(detail: detail)
        }
    }
}

/// A long-running operation the window reports progress for. The Windows client needs no
/// equivalent: `MainApp`, `Stop` and `Deregister` all run on the WPF UI thread, so the whole window
/// freezes for their duration and the user gets the (unmistakable) "not responding" feedback for
/// free. Here they are `async`/main-actor and the window would otherwise look idle.
private enum Activity: String {
    case starting = "Starting…"
    case stopping = "Stopping…"
    case deregistering = "Deregistering…"
    case grantingAccess = "Granting capture access…"
    case testingConnection = "Testing connection…"
}

struct MainView: View {
    @Environment(ClientController.self) private var controller

    @State private var alert: AppAlert?
    /// Only the activities this view drives itself. `.starting` comes from the controller, which
    /// already publishes `isStarting` for exactly this purpose.
    @State private var localActivity: Activity?
    /// `expAdvanced`, which starts collapsed on Windows. Held explicitly rather than left to the
    /// DisclosureGroup's own implicit state so the expanded layout can be driven directly.
    @State private var advancedExpanded = false

    private var activity: Activity? {
        if let localActivity { return localActivity }
        return controller.isStarting ? .starting : nil
    }

    private var busy: Bool { activity != nil }

    var body: some View {
        @Bindable var controller = controller

        VStack(spacing: 14) {
            header

            HStack(alignment: .bottom, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Callsign")
                    TextField("", text: $controller.callsign).frame(width: 120)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Registration Code")
                    TextField("", text: $controller.registrationCode).frame(width: 325)
                }
            }
            .disabled(controller.inputsLocked || busy)

            DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("For use by testing team only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Use test server", isOn: $controller.useTestServer)
                        .disabled(controller.inputsLocked || busy)
                        .help("Route messages to the DWMB development server instead of production. Cannot be changed while connected.")
                    // `btnTest_Click` exists in the Windows code but no XAML control is bound to it,
                    // so the shipping client has no way to run it. Wired up here, in Advanced,
                    // because that is where the original comment says testing controls belong.
                    Button("Test Connection") { Task { await testConnection() } }
                        .disabled(busy)
                        .help("Check that the DWMB server is reachable. Does not register you or send any message.")
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .frame(width: 470)

            HStack(spacing: 40) {
                Button("Start") { Task { await start() } }
                    // `isStarting` (not a view-local flag) because `start()` suspends on the
                    // adapter picker and nothing else observable changes while it does.
                    .disabled(busy || controller.isCapturing)
                    .help("Register and start forwarding!")
                Button("Stop") { Task { await stop() } }
                    // Deliberately NOT disabled when idle: pressing Stop with nothing running is
                    // how the user gets "You are not capturing.", exactly as on Windows.
                    .disabled(busy)
                    .help("Pause / stop capturing and forwarding.")
                Button("Deregister") { Task { await deregister() } }
                    .disabled(busy)
                    .help("Disconnect from the bot.")
            }
            .frame(width: 470)

            statusRow
            serverRow
            backupRow
            activityRow

            HStack {
                Text("v \(AppInfo.displayVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(16)
        .frame(width: 660)
        // ---------------------------------------------------------------------------------------
        // NOTHING at or above this point may carry `.disabled(...)`.
        //
        // SwiftUI passes `isEnabled` down through the environment, and presented sheets inherit the
        // environment of the view they are attached to. A `.disabled(busy)` here would therefore
        // reach inside the adapter sheet below and kill its own OK and Cancel buttons — while
        // `busy` is true for the entire time that sheet is up, because `start()` is suspended on
        // the continuation the sheet is supposed to resume. With `.interactiveDismissDisabled()`
        // removing the last escape hatch, that combination hangs the app permanently.
        // Every `.disabled(...)` above is scoped to a single row of controls for this reason.
        // ---------------------------------------------------------------------------------------
        .alert(alert?.title ?? "",
               isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }),
               presenting: alert) { item in
            switch item {
            case .message:
                Button("OK") {}
            case .captureAccessNeeded:
                Button("Grant Access…") { Task { await grantAccess() } }
                // Deliberately the DEFAULT (Return) button, which SwiftUI would otherwise give to
                // "Grant Access…" simply for being listed first. That button runs an installer with
                // administrator privileges; a stray Return -- or any programmatic dismissal of the
                // alert, which SwiftUI resolves to the default button's action -- must not be able
                // to trigger it. Observed during development: terminating the app while this alert
                // was up ran the installer. The Windows original has the same shape but its default
                // ("Yes", open the Npcap download page) is harmless.
                Button("Not now", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
            }
        } message: { item in
            Text(item.body)
        }
        .sheet(item: $controller.deviceRequest) { request in
            DeviceSelectionSheet(request: request)
                .interactiveDismissDisabled()
        }
        .task { logCaptureAccessAtStartup() }
    }

    // MARK: Subviews

    private var header: some View {
        HStack(alignment: .top) {
            if let logo = AppImages.logo {
                Image(nsImage: logo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 132, height: 132)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 8) {
                Text("Don't Wallop Me Bro")
                    .font(.system(size: 30, weight: .bold))
                    .fixedSize()
                Text("Notifies you on Discord when someone tries to reach you on VATSIM")
                    .font(.system(size: 15))
                    .italic()
                    .multilineTextAlignment(.center)
                    // Wrap rather than truncate: the sentence does not fit the column on one line.
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: 4) {
                Button {
                    NSWorkspace.shared.open(URL(string: "https://ko-fi.com/dontwallopmebro")!)
                } label: {
                    if let kofi = AppImages.kofi {
                        Image(nsImage: kofi).resizable().scaledToFit().frame(width: 90, height: 90)
                    } else {
                        Text("Ko-fi")
                    }
                }
                .buttonStyle(.plain)
                .help("Open my Ko-fi page")
                .accessibilityLabel("Ko-fi")
                Text("Buy me a cup of coffee?")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    // Bounded so this one caption does not claim a third of the header's width
                    // and squeeze the title into an ellipsis.
                    .frame(width: 118)
            }
        }
    }

    /// `txtStatusRegister`, `txtStatusCapture`, `txtStatusForward` — in the order the XAML declares
    /// them (`IComponentConnector.Connect` cases 9, 10, 11).
    private var statusRow: some View {
        HStack(spacing: 12) {
            statusField("Registered: \(Self.csharpBool(controller.isRegistered))",
                        good: controller.isRegistered,
                        help: "Read only field showing registration status.")
            statusField("Capturing: \(Self.csharpBool(controller.isCapturing))",
                        good: controller.isCapturing,
                        help: "Read only field showing forwarding status.")
            forwardField
        }
    }

    /// `UpdateStatus` interpolates a `bool?` with C#'s `$"..."`, which renders `True`/`False`.
    /// Swift's `"\(true)"` would print `true`, so the capital is applied explicitly.
    private static func csharpBool(_ value: Bool) -> String { value ? "True" : "False" }

    private var forwardField: some View {
        let status = controller.forwardStatus
        let spec: (text: String, foreground: Color, background: Color, help: String)
        if status.failures > 0 {
            let when = status.lastErrorDate.map(DWMBLogger.timestamp) ?? ""
            spec = ("Forwarding: \(status.failures) failed", .white, .firebrick,
                    "Last failure \(when): \(status.lastError ?? "")")
        } else if controller.isCapturing {
            spec = ("Forwarding: OK", .wpfGreen, .lightGray,
                    "All captured messages have forwarded successfully.")
        } else {
            spec = ("Forwarding: —", .statusIdleText, .lightYellow, "Message-forwarding health (idle).")
        }
        return statusField(spec.text, foreground: spec.foreground, background: spec.background, help: spec.help)
    }

    /// Server-path health — the meaning the red status box used to carry. Always present so the
    /// window never reflows; red only while wallops are on backup.
    private var serverRow: some View {
        // A session with neither channel configured has nothing to deliver through, so the outage
        // lines must not promise a backup that does not exist — that is the one moment the claim is
        // read as reassurance. Same red: it is still the bad news, only truthfully worded.
        let backup: String
        if case .active(false, false, _) = controller.backupState {
            backup = " — no backup channel"
        } else {
            backup = " — backup delivery active"
        }
        let spec: (text: String, alert: Bool, help: String)
        switch controller.serverStatus {
        case .idle:
            spec = ("Server: —", false, "Whether the DWMB server is accepting this client's messages.")
        case .online:
            spec = ("Server: online", false, "Messages are forwarded through the DWMB server.")
        case .unreachable(let since):
            spec = ("Server: unreachable since \(DWMBLogger.timestamp(since))\(backup)", true,
                    "The DWMB server is not answering. Wallops are delivered by the backup channels below until it is back.")
        case .registrationPending:
            spec = ("Server: reachable, registration pending\(backup)", true,
                    "The server answers but does not know this client. Registration is retried automatically; wallops use backup meanwhile.")
        }
        return captionRow(spec.text, alert: spec.alert, help: spec.help)
    }

    /// Which backup channels this session has. `Backup: —` when idle, for the same no-reflow reason.
    private var backupRow: some View {
        let spec: (text: String, alert: Bool)
        switch controller.backupState {
        case .idle:
            spec = ("Backup: —", false)
        case .active(let discord, let mac, let problem):
            // Split in two so the problem form can use the short name alone: appended to the long
            // one it said "backup.env" twice and pushed the actual problem into the middle of the
            // line — exactly what `.truncationMode(.middle)` below eats first.
            let channels: String, why: String
            switch (discord, mac) {
            case (true, true): channels = "Discord + Mac"; why = ""
            case (true, false): channels = "Discord only"; why = ""
            case (false, true): channels = "Mac only"; why = " (no Discord webhook in backup.env)"
            case (false, false): channels = "none"; why = " — no Discord webhook in backup.env, Mac notifications unavailable"
            }
            if let problem {
                spec = ("Backup: \(channels) — backup.env: \(problem)", true)
            } else {
                spec = ("Backup: \(channels)\(why)", !discord && !mac)
            }
        }
        return captionRow(spec.text, alert: spec.alert,
                          help: "Where wallops go when the server is unreachable. Configure in backup.env (Help → Open Backup Config).")
    }

    private func captionRow(_ text: String, alert: Bool, help: String) -> some View {
        HStack {
            Text(text)
                .font(.caption)
                .foregroundStyle(alert ? Color.red : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .frame(width: 470, height: 14)
        .help(help)
    }

    private func statusField(_ text: String, good: Bool, help: String) -> some View {
        statusField(text,
                    foreground: good ? .wpfGreen : .statusIdleText,
                    background: good ? .lightGray : .lightYellow,
                    help: help)
    }

    private func statusField(_ text: String, foreground: Color, background: Color, help: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(foreground)
            .frame(width: 150, height: 22)
            .background(background)
            .help(help)
    }

    /// Always occupies its row so that showing progress never reflows the window. When nothing is in
    /// flight it names the adapter the capture is running on: `beginCapture` now picks the primary
    /// adapter silently instead of asking, and this is the only place a wrong guess is visible
    /// without opening log.txt.
    private var activityRow: some View {
        HStack(spacing: 6) {
            if let activity {
                ProgressView().controlSize(.small)
                Text(activity.rawValue).font(.caption).foregroundStyle(.secondary)
            } else if let adapter = controller.selectedDeviceName {
                Text("Capturing on \(adapter)")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("The network adapter DWMB selected automatically. If no messages arrive, check this is the adapter carrying your VATSIM connection.")
            }
        }
        .frame(height: 16)
    }

    // MARK: Actions

    /// `btnStart_Click`.
    private func start() async {
        // Checked here rather than at launch, and *before* `controller.start()` rather than letting
        // the capture fail: start() registers with the server before it opens the adapter, so
        // running it without capture access would leave the user registered-but-not-capturing, with
        // inputs locked and a live server-side registration, purely to reach a failure we can see
        // coming. Windows has no equivalent because it checks for Npcap at startup instead.
        if case .denied(let detail) = BPFAccess.check() {
            controller.logger.log("[STARTUP] BPF capture access not available: \(detail)")
            alert = .captureAccessNeeded(detail: detail)
            return
        }
        // Asked here, not at launch (same rule as the capture-access prompt), and not awaited:
        // the system dialog must not hold up registration.
        Task { await MacNotifier.requestAuthorization(logger: controller.logger) }
        // No view-local busy flag: `controller.isStarting` covers the whole call, including the
        // stretch where it is suspended waiting for the adapter sheet.
        switch await controller.start() {
        case .failure(let error):
            alert = .message(title: "DWMB - Error",
                             body: error.errorDescription ?? "Unknown error during startup.")
        case .success where controller.isBackupOnly:
            // Success, but a degraded one the user must know about. One alert slot, one alert:
            // a backup-only start returns .success, so this never competes with an error.
            alert = .message(title: "DWMB - Backup Mode", body: backupModeMessage)
        case .success:
            break
        }
    }

    private var backupModeMessage: String {
        let channels: String
        if case .active(let discord, _, _) = controller.backupState, discord {
            channels = "Discord + Mac notifications"
        } else {
            channels = "Mac notifications only"
        }
        return "The DWMB server could not be reached. Capturing anyway — wallops will be delivered by \(channels) until it is back. Registration is retried automatically."
    }

    /// `btnStop_Click`.
    private func stop() async {
        localActivity = .stopping
        await letTheWindowDraw()
        let stopped = controller.stop()
        localActivity = nil
        alert = .message(title: "DWMB - Caution",
                         body: stopped ? "Successfully Stopped Capture."
                                       : "You are not capturing.  There is nothing to stop.")
    }

    /// `btnDeregister_Click`. It does **not** call `stop()` first: `ClientController.deregister()`
    /// already does, and Windows discards that return value too — so no stop alert is shown here.
    ///
    /// Windows shows two modal dialogs when `Deregister` throws: the MAYDAY box from
    /// `DWMBClient.Deregister`'s catch, and then this one, because the catch returns false. Only
    /// this one is reproduced. It carries the entire actionable instruction and Windows shows it on
    /// *both* failure paths, whereas MAYDAY adds nothing the log does not already keep — and
    /// `deregister() -> Bool` cannot tell the two paths apart anyway.
    private func deregister() async {
        // stop() clears isBackupOnly, so the mode is read before the call. A registration held
        // from an earlier Start still goes through the server as usual, so both flags are checked.
        let wasBackupOnly = controller.isBackupOnly && !controller.isRegistered
        localActivity = .deregistering
        await letTheWindowDraw()
        let ok = await controller.deregister()
        localActivity = nil
        if ok {
            alert = .message(title: "DWMB", body: wasBackupOnly
                             ? "Stopped capturing. There was no server registration to remove."
                             : "Successfully deregistered and stopped capturing!")
        } else {
            alert = .message(title: "DWMB - Error",
                             body: "De-registration failed.\nYou need to DM the bot with 'remove'!!")
        }
    }

    /// `btnTest_Click`. Needs no registration code and sends nothing, so it stays enabled while
    /// registered — it is the one control that is useful precisely when something is not working.
    private func testConnection() async {
        localActivity = .testingConnection
        await letTheWindowDraw()
        let (reachable, url) = await controller.testConnection()
        localActivity = nil
        let where_ = url.map { "\n\n\($0.absoluteString)" } ?? ""
        alert = .message(title: "DWMB - Test",
                         body: "Connection test response: \(Self.csharpBool(reachable))" + where_)
    }

    /// `MainWindow.CheckNpcapInstalled`, macOS flavour — but **log-only**.
    ///
    /// Windows raises its equivalent at startup, where the remedy is a harmless "open the Npcap
    /// download page?" question. The macOS remedy is an administrator-password prompt that installs
    /// a LaunchDaemon, which is far too heavy to fire at people before they have asked for anything;
    /// the user asked for it to stop. `start()` raises it instead, at the one moment it is both
    /// motivated and actionable. The log line is kept so the diagnostic still lands in log.txt.
    private func logCaptureAccessAtStartup() {
        if case .denied(let detail) = BPFAccess.check() {
            controller.logger.log("[STARTUP] BPF capture access not available: \(detail)")
        }
    }

    private func grantAccess() async {
        localActivity = .grantingAccess
        await letTheWindowDraw()
        // Blocking, and it waits on an interactive admin prompt — never on the main actor.
        let result = await Task.detached { BPFAccess.grantAccess() }.value
        localActivity = nil
        switch result {
        case .granted:
            controller.logger.log("[STARTUP] ChmodBPF helper installed.")
            if case .available = BPFAccess.check() {
                alert = .message(title: "DWMB", body: "Capture access granted. You can press Start now.")
            } else {
                alert = .message(title: "DWMB",
                                 body: "Capture access will be available after you log out and back in.")
            }
        case .cancelled:
            break
        case .failed(let why):
            controller.logger.log("[STARTUP] ChmodBPF install failed: \(why)")
            alert = .message(title: "DWMB - Error", body: "Could not grant capture access:\n\(why)")
        }
    }

    /// Hands the run loop back so AppKit can commit and draw the frame that shows the activity
    /// indicator, before the caller blocks the main actor.
    ///
    /// `ClientController.stop()` busy-waits for the libpcap reader thread to join — up to the
    /// 2000 ms read timeout, sometimes longer on a quiet interface. CoreAnimation commits from a
    /// run-loop observer on the main thread, so `localActivity = .stopping` followed straight by
    /// `stop()` in one main-actor turn cannot draw: the window's next chance to redraw is after
    /// the stall it is meant to be reporting. `await Task.yield()` only re-enqueues onto the main
    /// actor, and the main queue can be drained several jobs at a time inside a single run-loop
    /// callback, so it does not guarantee the observer runs in between. A short sleep is resumed
    /// by a timer, which by construction means the run loop went idle first — and 60 ms against a
    /// 2 s stall costs nothing.
    private func letTheWindowDraw() async {
        try? await Task.sleep(for: .milliseconds(60))
    }
}

/// The status-box palette. In light appearance these are the literal `System.Windows.Media.Colors`
/// the WPF window assigns, so the boxes look exactly like the Windows original.
///
/// Dark appearance re-pitches the same *roles* rather than reproducing the literals: `#D3D3D3` and
/// `#FFFFE0` are near-white and read as three glaring islands on a dark window, and `#008000` is too
/// dark to stay legible once they are dimmed. Meaning is unchanged — green is active, red is
/// failures, the neutral box is idle — and each dark value keeps its light counterpart's contrast
/// direction against its own background. Built with a dynamic `NSColor` rather than
/// `@Environment(\.colorScheme)` so the window repaints when the system appearance changes while it
/// is open, without every call site having to thread the scheme through.
private extension Color {
    static func appearanceAware(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double((hex >> 16) & 0xFF) / 255,
                           green: Double((hex >> 8) & 0xFF) / 255,
                           blue: Double(hex & 0xFF) / 255,
                           alpha: 1)
        })
    }

    /// `Colors.Green` — brightened for dark, where #008000 is barely readable.
    static let wpfGreen = appearanceAware(light: 0x008000, dark: 0x3DDC64)
    /// `Colors.LightGray`, the "active" box background.
    static let lightGray = appearanceAware(light: 0xD3D3D3, dark: 0x23302A)
    /// `Colors.LightYellow`, the idle box background.
    static let lightYellow = appearanceAware(light: 0xFFFFE0, dark: 0x33332A)
    /// `Colors.Firebrick`, the failure background; white text sits on it in both appearances.
    static let firebrick = appearanceAware(light: 0xB22222, dark: 0x8F2020)
    /// `Colors.Black`, the idle box's text — inverted for dark so it is not black-on-near-black.
    static let statusIdleText = appearanceAware(light: 0x000000, dark: 0xE4E4E6)
}
