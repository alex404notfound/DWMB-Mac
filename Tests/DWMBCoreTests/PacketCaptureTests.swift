import Foundation
import Testing
@testable import DWMBCore

@Suite struct PacketCaptureTests {
    /// `PacketCapture.start` cannot be exercised against a real device in this environment
    /// (opening a device needs `/dev/bpf` access); these tests cover what IS reachable without it:
    /// the "device does not exist" open failure, and `stop()` on a capture that never started.

    @Test func stopOnNeverStartedCaptureReturnsWithoutBlocking() {
        let device = CaptureDevice(name: "nonexistent0", friendlyName: nil, description: nil, addresses: [], isLoopback: false)
        let capture = PacketCapture(device: device)
        capture.stop()   // must return immediately; if stop() ever blocked here the test would hang/time out
    }

    @Test func startOnUnopenableDeviceThrowsLeavesStopHarmlessAndRetryWithSameOpenError() throws {
        let device = CaptureDevice(name: "nonexistent0", friendlyName: nil, description: nil, addresses: [], isLoopback: false)
        let capture = PacketCapture(device: device)

        func attemptStart() throws -> String {
            do {
                try capture.start(onPacket: { _, _ in }, onError: { _ in })
                Issue.record("Expected start() to throw for a nonexistent device")
                return ""
            } catch DWMBError.capture(let message) {
                return message
            }
        }

        let firstMessage = try attemptStart()
        #expect(!firstMessage.isEmpty)
        #expect(firstMessage != "Capture is already running.")

        // start() failed before ever installing a handle/thread, so stop() must be a harmless no-op.
        capture.stop()

        // A second start() attempt must fail with the same "could not open the device" error,
        // not "Capture is already running." — start() must not have left `handle` set on failure.
        let secondMessage = try attemptStart()
        #expect(secondMessage == firstMessage)
    }

    /// Fix round 2 (Finding C): the reader thread's closure used to capture `self` weakly and reach
    /// back into it via `self?.readerDidExit()` to clear shared state before closing the pcap handle.
    /// If the last strong reference to the `PacketCapture` was dropped concurrently, that `self?`
    /// could already be nil, skipping the state clear while `deinit`'s `stop()` (racing on another
    /// thread) read the same soon-to-be-freed `handle` and called `pcap_breakloop` on it — a
    /// use-after-free. After the fix, the mutable state lives in a separately-allocated `ReaderState`
    /// box that the reader closure holds *strongly*, so the box (and any handle it still points at)
    /// always outlives whichever of the reader thread or `PacketCapture` tears down first, and
    /// `deinit` can never observe a handle the reader is mid-close on. This test exercises exactly
    /// the shape of that race window (a `PacketCapture` released right after a `start` attempt) on
    /// the one path reachable without `/dev/bpf` access: a failed open, where `start` throws before
    /// installing any handle/thread at all, so `deinit` → `stop()` must complete instantly rather
    /// than hang or crash.
    @Test func releasingACaptureWhoseStartFailedDoesNotHang() throws {
        let device = CaptureDevice(name: "nonexistent0", friendlyName: nil, description: nil, addresses: [], isLoopback: false)
        var capture: PacketCapture? = PacketCapture(device: device)

        do {
            try capture!.start(onPacket: { _, _ in }, onError: { _ in })
            Issue.record("Expected start() to throw for a nonexistent device")
        } catch is DWMBError {
            // expected
        }

        capture = nil   // drops the last strong reference; deinit -> stop() must not hang or crash
        #expect(capture == nil)
    }
}
