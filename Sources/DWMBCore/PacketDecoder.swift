import Foundation

/// Minimal replacement for PacketDotNet's `Packet.ParsePacket(...).Extract<TcpPacket>().PayloadData`.
public enum PacketDecoder {
    public static let dltNull: Int32 = 0
    public static let dltEN10MB: Int32 = 1
    public static let dltRaw: Int32 = 12
    public static let dltLoop: Int32 = 108

    /// Returns the TCP payload, or nil if the frame is not TCP, is malformed, or has no payload.
    public static func tcpPayload(linkType: Int32, packet: [UInt8]) -> [UInt8]? {
        guard let ipStart = ipOffset(linkType: linkType, packet: packet), ipStart < packet.count else { return nil }
        return tcpPayload(ip: packet[ipStart...])
    }

    static func ipOffset(linkType: Int32, packet: [UInt8]) -> Int? {
        switch linkType {
        case dltEN10MB:
            guard packet.count >= 14 else { return nil }
            var typeIndex = 12
            var etherType = UInt16(packet[12]) << 8 | UInt16(packet[13])
            if etherType == 0x8100 {                       // 802.1Q VLAN tag
                guard packet.count >= 18 else { return nil }
                typeIndex = 16
                etherType = UInt16(packet[16]) << 8 | UInt16(packet[17])
            }
            guard etherType == 0x0800 || etherType == 0x86DD else { return nil }
            return typeIndex + 2
        case dltNull, dltLoop:
            return packet.count >= 4 ? 4 : nil            // 4-byte address family; IP version nibble is checked next
        case dltRaw:
            return 0
        default:
            return nil
        }
    }

    static func tcpPayload(ip: ArraySlice<UInt8>) -> [UInt8]? {
        let b = ip.startIndex
        guard let first = ip.first else { return nil }
        switch first >> 4 {
        case 4:
            guard ip.count >= 20 else { return nil }
            let ihl = Int(first & 0x0f) * 4
            let total = Int(UInt16(ip[b + 2]) << 8 | UInt16(ip[b + 3]))
            guard ihl >= 20, total >= ihl, ip.count >= ihl, ip[b + 9] == 6 else { return nil }
            let end = min(b + total, ip.endIndex)
            return tcpPayload(segment: ip[(b + ihl)..<end])
        case 6:
            guard ip.count >= 40, ip[b + 6] == 6 else { return nil }
            let plen = Int(UInt16(ip[b + 4]) << 8 | UInt16(ip[b + 5]))
            let end = min(b + 40 + plen, ip.endIndex)
            return tcpPayload(segment: ip[(b + 40)..<end])
        default:
            return nil
        }
    }

    static func tcpPayload(segment: ArraySlice<UInt8>) -> [UInt8]? {
        let b = segment.startIndex
        guard segment.count >= 20 else { return nil }
        let offset = Int(segment[b + 12] >> 4) * 4
        guard offset >= 20, segment.count > offset else { return nil }
        return Array(segment[(b + offset)...])
    }
}
