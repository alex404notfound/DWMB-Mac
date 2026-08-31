import Foundation
import SystemConfiguration
import CPcap

public struct CaptureDevice: Identifiable, Hashable, Sendable {
    public let name: String            // BSD name, e.g. "en0"
    public let friendlyName: String?   // e.g. "Wi-Fi" (from SystemConfiguration)
    public let description: String?    // pcap description, usually nil on macOS
    public let addresses: [String]
    public let isLoopback: Bool

    public init(name: String, friendlyName: String?, description: String?, addresses: [String], isLoopback: Bool) {
        self.name = name; self.friendlyName = friendlyName; self.description = description
        self.addresses = addresses; self.isLoopback = isLoopback
    }

    public var id: String { name }

    /// True for an address that can carry a routed TCP connection — i.e. not an autoconfigured
    /// link-local one (IPv4 169.254/16, IPv6 fe80::/10).
    static func isRoutable(_ address: String) -> Bool {
        let a = address.lowercased()
        return !a.hasPrefix("169.254.") && !a.hasPrefix("fe80:")
    }

    public var routableAddresses: [String] { addresses.filter(Self.isRoutable) }

    /// Windows client only listed adapters carrying one of the host's own IPs.
    ///
    /// Ported literally as `!addresses.isEmpty`, that rule means something far weaker on macOS than
    /// it did on Windows: a Mac carries a crowd of virtual interfaces holding nothing but an
    /// autoconfigured link-local address — `awdl0` (AirDrop), `llw0`, and one `utun*` per VPN or
    /// Handoff tunnel. That turned "more than one adapter" from the rare case the Windows picker was
    /// built for into the normal one: 12 candidates on the port's test machine, of which exactly one
    /// carried traffic, so the user was asked to pick their real adapter out of eleven decoys.
    /// A link-local address is not "one of the host's own IPs" in the sense the Windows rule meant,
    /// so requiring a routable one restores the original intent rather than narrowing it.
    public var isEligible: Bool { !isLoopback && !routableAddresses.isEmpty }

    /// Same shape as the Windows adapter picker: `Friendly  —  Description  (ips)`.
    public var displayName: String {
        let desc = description ?? name
        let friendly = friendlyName ?? desc
        let ips = addresses.isEmpty ? "no IP" : addresses.joined(separator: ", ")
        return "\(friendly)  —  \(desc)  (\(ips))"
    }
}

public enum CaptureDevices {
    public static func eligible(from devices: [CaptureDevice]) -> [CaptureDevice] {
        devices.filter(\.isEligible)
    }

    public static func eligible() throws -> [CaptureDevice] {
        eligible(from: try all())
    }

    /// `pcap_findalldevs` + SystemConfiguration display names.
    public static func all() throws -> [CaptureDevice] {
        var errbuf = [CChar](repeating: 0, count: Int(PCAP_ERRBUF_SIZE))
        var list: UnsafeMutablePointer<pcap_if_t>? = nil
        guard pcap_findalldevs(&list, &errbuf) == 0 else {
            throw DWMBError.capture(String(cString: errbuf))
        }
        defer { pcap_freealldevs(list) }
        let friendly = interfaceDisplayNames()

        var result: [CaptureDevice] = []
        var cursor = list
        while let dev = cursor {
            let d = dev.pointee
            let name = String(cString: d.name)
            var addresses: [String] = []
            var addrCursor = d.addresses
            while let a = addrCursor {
                if let sa = a.pointee.addr, let s = string(from: sa) { addresses.append(s) }
                addrCursor = a.pointee.next
            }
            result.append(CaptureDevice(
                name: name,
                friendlyName: friendly[name],
                description: d.description.map { String(cString: $0) },
                addresses: addresses,
                isLoopback: (d.flags & UInt32(PCAP_IF_LOOPBACK)) != 0))
            cursor = d.next
        }
        return result
    }

    static func string(from sa: UnsafeMutablePointer<sockaddr>) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                var addr = p.pointee.sin_addr
                return inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)).map { String(cString: $0) }
            }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                var addr = p.pointee.sin6_addr
                return inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)).map { String(cString: $0) }
            }
        default:
            return nil
        }
    }

    /// BSD name of the interface backing the default route — `en0` normally, or the tunnel when a
    /// VPN is up. Read from the same SystemConfiguration store `route -n get default` reflects.
    /// Nil when the Mac has no default route at all.
    public static func primaryInterfaceName() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "DWMB" as CFString, nil, nil) else { return nil }
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            if let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
               let name = dict["PrimaryInterface"] as? String, !name.isEmpty {
                return name
            }
        }
        return nil
    }

    /// The adapter the host itself routes through, when it is one of `devices`.
    public static func preferred(named primary: String?, from devices: [CaptureDevice]) -> CaptureDevice? {
        guard let primary else { return nil }
        return devices.first { $0.name == primary }
    }

    static func interfaceDisplayNames() -> [String: String] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var names: [String: String] = [:]
        for i in interfaces {
            if let bsd = SCNetworkInterfaceGetBSDName(i) as String?,
               let display = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? {
                names[bsd] = display
            }
        }
        return names
    }
}
