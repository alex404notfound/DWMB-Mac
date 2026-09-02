import AppKit
import SwiftUI
import DWMBCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` launches a bare Mach-O with no bundle, which AppKit treats as a background
        // process: without this the window is created but never shown or focused.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    // The Windows client is a single-window app that exits with its window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct DWMBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var controller: ClientController

    init() {
        let logger = DWMBLogger()
        // No notifier without a bundle: `MacNotifier.forward` would be a silent no-op, and a
        // backup-only Start must know it has nothing to deliver through.
        _controller = State(initialValue: ClientController(
            logger: logger,
            localNotifier: MacNotifier.isAvailable ? MacNotifier(logger: logger) : nil))
    }

    var body: some Scene {
        Window("Don't Wallop Me Bro", id: "main") {
            MainView()
                .environment(controller)
        }
        .windowResizability(.contentSize)
        .commands {
            // A WPF window has no menu bar; a Mac app must have one. Only the two entries the
            // Windows UI offers elsewhere (the site link, and the log file the alerts point at)
            // are added — no new capability, just somewhere to put them.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .help) {
                Button("DontWallopMeBro.com") {
                    NSWorkspace.shared.open(URL(string: "https://www.dontwallopmebro.com")!)
                }
                Button("Open Log File") {
                    NSWorkspace.shared.activateFileViewerSelecting([controller.logger.fileURL])
                }
                Button("Open Backup Config") {
                    // Creates the commented template first, so there is always a file to reveal.
                    BackupConfig.writeTemplateIfMissing()
                    NSWorkspace.shared.activateFileViewerSelecting([BackupConfig.defaultFileURL])
                }
            }
        }
    }
}
