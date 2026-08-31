import SwiftUI
import DWMBCore

/// Port of `DeviceSelectionWindow`. Shown as a sheet instead of a modal `ShowDialog()` window.
///
/// The request owns the `CheckedContinuation` that `ClientController.start()` is parked on, so
/// every path out of this view must reach `request.choose(_:)` exactly once. `choose` is
/// idempotent and the request resumes with `nil` from its own `deinit`, so a sheet that is torn
/// down without a decision still releases `start()` — but the view must not rely on that: the
/// sheet is presented with `.interactiveDismissDisabled()`, matching the Windows dialog, which
/// has no close box either.
struct DeviceSelectionSheet: View {
    let request: DeviceSelectionRequest

    @State private var selection: CaptureDevice.ID?
    @State private var noSelectionAlert = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("DWMB - Select Network Adapter")
                .font(.headline)
            Text("More than one network adapter was found. Select the one that carries your VATSIM connection (usually your main Wi-Fi or Ethernet adapter), then click OK.")
                .fixedSize(horizontal: false, vertical: true)

            List(request.devices, selection: $selection) { device in
                Text(device.displayName)
                    .contentShape(Rectangle())
                    // `simultaneousGesture` so the double click still lets the list apply its own
                    // single-click selection first; `onTapGesture` would swallow it.
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        selection = device.id
                        request.choose(device)
                    })
            }
            .frame(minHeight: 160)

            HStack {
                Spacer()
                Button("Cancel") { request.choose(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("OK") { confirmSelection() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 360)
        // `lstDevices.SelectedIndex = 0` in the Windows constructor.
        .onAppear { selection = request.devices.first?.id }
        .alert("DWMB", isPresented: $noSelectionAlert) {
            Button("OK") {}
        } message: {
            Text("Please select an adapter first.")
        }
    }

    private func confirmSelection() {
        guard let selection, let device = request.devices.first(where: { $0.id == selection }) else {
            // `DeviceSelectionWindow.Confirm`'s else branch. Reachable here because a macOS `List`
            // lets the user clear the selection by clicking empty space below the rows.
            noSelectionAlert = true
            return
        }
        request.choose(device)
    }
}
