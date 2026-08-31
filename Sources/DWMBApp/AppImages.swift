import AppKit
import SwiftUI

/// The two bitmaps the Windows window shows: the logo (`dwmb-20autopilot-20icon.png` there) and the
/// Ko-fi QR code. Loaded once and cached — SwiftUI re-evaluates `body` freely, and decoding a
/// 499x470 PNG on every pass would be wasteful.
///
/// Main-actor isolated so the cached `NSImage`s (which are not `Sendable`) are only ever touched
/// from the UI, which is the only place that wants them.
@MainActor
enum AppImages {
    static let logo = image(named: "dwmb-logo")
    static let kofi = image(named: "kofi_qrcode")

    /// `Package.swift` copies the whole `Resources` directory, so the files keep that prefix
    /// inside the generated bundle.
    static func image(named name: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }
}
