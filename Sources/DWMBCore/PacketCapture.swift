import Foundation
import CPcap

public protocol PacketCapturing: AnyObject, Sendable {
    /// `onError` is called at most once, from the reader thread, if capture ends because of a
    /// libpcap read error; the capture is already closed when it fires and `start` may be called again.
    func start(onPacket: @escaping @Sendable (_ linkType: Int32, _ packet: [UInt8]) -> Void,
               onError: @escaping @Sendable (_ message: String) -> Void) throws
    func stop()
}

/// Shared between `PacketCapture` and its reader thread; outlives whichever dies first, so there is
/// no window where the reader is closing a handle that `PacketCapture`'s own `deinit` also reaches
/// for through a now-dangling reference.
private final class ReaderState: @unchecked Sendable {
    let lock = NSLock()
    var handle: OpaquePointer?     // non-nil while the pcap handle is open
    var thread: Thread?            // non-nil until the reader has closed the handle
}

/// libpcap wrapper: open live, apply BPF filter, read packets on a background thread.
/// Mirrors SharpPcap usage in `DWMBClient.BeginCapture` (snaplen 65535, not promiscuous, 2 s timeout).
///
/// `@unchecked Sendable` invariant: all mutable state (the pcap handle, the reader thread) lives in
/// `ReaderState` and is only ever read or written while holding `state.lock`. The reader closure
/// captures `state` STRONGLY — never `self`, weak or otherwise — alongside value-type locals (the
/// handle, link type) and the two `@Sendable` callbacks. Because the closure keeps `state` alive,
/// `state` (and whatever handle it still references) always outlives both `PacketCapture` itself and
/// the reader thread's own teardown, so there is no path where `deinit`/`stop()` can observe or touch
/// a handle the reader has already freed, or vice versa.
public final class PacketCapture: PacketCapturing, @unchecked Sendable {
    public let device: CaptureDevice
    public let filter: String
    private let state = ReaderState()

    public init(device: CaptureDevice, filter: String = "tcp port 6809") {
        self.device = device
        self.filter = filter
    }

    public func start(onPacket: @escaping @Sendable (Int32, [UInt8]) -> Void,
                       onError: @escaping @Sendable (String) -> Void) throws {
        state.lock.lock(); defer { state.lock.unlock() }
        guard state.handle == nil && state.thread == nil else {
            throw DWMBError.capture("Capture is already running.")
        }

        var errbuf = [CChar](repeating: 0, count: Int(PCAP_ERRBUF_SIZE))
        guard let h = pcap_open_live(device.name, 65535, 0, 2000, &errbuf) else {
            throw DWMBError.capture(String(cString: errbuf))
        }
        var program = bpf_program()
        guard pcap_compile(h, &program, filter, 1, UInt32.max) == 0 else {
            let msg = String(cString: pcap_geterr(h)); pcap_close(h)
            throw DWMBError.capture("Could not compile filter '\(filter)': \(msg)")
        }
        let applied = pcap_setfilter(h, &program)
        pcap_freecode(&program)
        guard applied == 0 else {
            let msg = String(cString: pcap_geterr(h)); pcap_close(h)
            throw DWMBError.capture("Could not apply filter: \(msg)")
        }

        let linkType = pcap_datalink(h)
        let t = Thread { [state, onPacket, onError] in
            var header: UnsafeMutablePointer<pcap_pkthdr>? = nil
            var bytes: UnsafePointer<UInt8>? = nil
            var exitCode: Int32 = -2
            readLoop: while true {
                let rc = pcap_next_ex(h, &header, &bytes)
                if rc == 1, let hdr = header, let b = bytes {
                    onPacket(linkType, Array(UnsafeBufferPointer(start: b, count: Int(hdr.pointee.caplen))))
                } else if rc == 0 {
                    continue readLoop     // read timeout, loop again (also lets pcap_breakloop take effect)
                } else {
                    exitCode = rc         // -1 error, -2 breakloop
                    break readLoop
                }
            }

            // Read the error text (if any) while `h` is still open.
            let errorMessage: String? = exitCode == -1 ? String(cString: pcap_geterr(h)) : nil

            // Clear `handle` first so a concurrent `stop()` can no longer observe it (and therefore
            // can no longer call `pcap_breakloop` on it) once we're about to close it.
            state.lock.lock(); state.handle = nil; state.lock.unlock()
            pcap_close(h)
            // Clear `thread` only AFTER the close completes, so a foreign-thread `stop()` that
            // already saw `thread != nil` keeps waiting until the handle is actually closed, not
            // merely until it was flagged for closing.
            state.lock.lock(); state.thread = nil; state.lock.unlock()

            if let errorMessage {
                onError(errorMessage)
            }
        }
        t.name = "DWMB.PacketCapture"
        state.handle = h
        state.thread = t
        t.start()
    }

    public func stop() {
        state.lock.lock()
        if let h = state.handle { pcap_breakloop(h) }   // non-blocking flag set; safe while the lock is held
        let t = state.thread
        state.lock.unlock()
        if let t, t !== Thread.current {   // from a foreign thread: wait until the reader has closed the handle
            while !t.isFinished { usleep(20_000) }
        }                                    // from the reader thread (inside onPacket), or nothing running: return immediately
    }

    deinit { stop() }
}
