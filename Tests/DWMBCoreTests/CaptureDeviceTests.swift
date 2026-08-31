import Foundation
import Testing
@testable import DWMBCore

@Suite struct CaptureDeviceTests {
    @Test func eligibleDevicesHaveAnAddressAndAreNotLoopback() {
        let en0 = CaptureDevice(name: "en0", friendlyName: "Wi-Fi", description: nil, addresses: ["192.168.1.5"], isLoopback: false)
        let lo0 = CaptureDevice(name: "lo0", friendlyName: nil, description: nil, addresses: ["127.0.0.1"], isLoopback: true)
        let awdl = CaptureDevice(name: "awdl0", friendlyName: nil, description: nil, addresses: [], isLoopback: false)
        #expect(CaptureDevices.eligible(from: [en0, lo0, awdl]) == [en0])
    }

    /// The reason the adapter picker used to fire on every Mac: `awdl0`, `llw0` and each `utun*`
    /// hold an autoconfigured link-local address and nothing else, so a literal port of the Windows
    /// "has an IP" rule counted all eleven of them as real candidates alongside the one that works.
    @Test func linkLocalOnlyAdaptersAreNotEligible() {
        let en0 = CaptureDevice(name: "en0", friendlyName: "Wi-Fi", description: nil,
                                addresses: ["192.168.68.62", "fe80::1ca8"], isLoopback: false)
        let awdl = CaptureDevice(name: "awdl0", friendlyName: nil, description: nil,
                                 addresses: ["fe80::1c50"], isLoopback: false)
        let utun = CaptureDevice(name: "utun4", friendlyName: nil, description: nil,
                                 addresses: ["fe80::d9c0"], isLoopback: false)
        let selfAssigned = CaptureDevice(name: "en7", friendlyName: nil, description: nil,
                                         addresses: ["169.254.13.9"], isLoopback: false)
        let vpn = CaptureDevice(name: "utun9", friendlyName: "VPN", description: nil,
                                addresses: ["10.8.0.6"], isLoopback: false)
        #expect(CaptureDevices.eligible(from: [en0, awdl, utun, selfAssigned, vpn]) == [en0, vpn])
    }

    /// `preferred` is name-matched, so it selects nothing rather than guessing when the default
    /// route runs over an interface libpcap did not offer.
    @Test func preferredPicksTheDefaultRouteAdapterOrNothing() {
        let en0 = CaptureDevice(name: "en0", friendlyName: "Wi-Fi", description: nil, addresses: ["10.0.0.2"], isLoopback: false)
        let en1 = CaptureDevice(name: "en1", friendlyName: "Ethernet", description: nil, addresses: ["10.0.0.3"], isLoopback: false)
        #expect(CaptureDevices.preferred(named: "en1", from: [en0, en1]) == en1)
        #expect(CaptureDevices.preferred(named: "utun4", from: [en0, en1]) == nil)
        #expect(CaptureDevices.preferred(named: nil, from: [en0, en1]) == nil)
    }

    @Test func displayNameMatchesWindowsFormat() {
        let d = CaptureDevice(name: "en0", friendlyName: "Wi-Fi", description: nil, addresses: ["192.168.1.5", "fe80::1"], isLoopback: false)
        #expect(d.displayName == "Wi-Fi  —  en0  (192.168.1.5, fe80::1)")
        let e = CaptureDevice(name: "en5", friendlyName: nil, description: "USB LAN", addresses: [], isLoopback: false)
        #expect(e.displayName == "USB LAN  —  USB LAN  (no IP)")
    }

    @Test func enumeratingRealDevicesDoesNotThrowAndStripsScopeIds() throws {
        // pcap_findalldevs works without BPF access; opening a device does not.
        let devices = try CaptureDevices.all()
        #expect(!devices.isEmpty)
        for d in devices { for a in d.addresses { #expect(!a.contains("%")) } }
    }
}
