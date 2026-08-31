import Foundation
import Testing
@testable import DWMBCore

/// Hand-built frames. All lengths are computed so tests exercise the real header parsing.
enum Frames {
    static func tcp(payload: [UInt8], dataOffsetWords: UInt8 = 5, options: [UInt8] = []) -> [UInt8] {
        var h: [UInt8] = [0x1a, 0x99,            // src port 6809
                          0xc0, 0x00,            // dst port
                          0, 0, 0, 1,            // seq
                          0, 0, 0, 1,            // ack
                          dataOffsetWords << 4, 0x18, // data offset, flags PSH|ACK
                          0xff, 0xff, 0, 0, 0, 0] // window, checksum, urgent
        h += options
        return h + payload
    }
    static func ipv4(proto: UInt8 = 6, segment: [UInt8], trailingPad: Int = 0) -> [UInt8] {
        let total = 20 + segment.count
        var h: [UInt8] = [0x45, 0, UInt8(total >> 8), UInt8(total & 0xff),
                          0, 0, 0x40, 0, 64, proto, 0, 0,
                          10, 0, 0, 1, 10, 0, 0, 2]
        h += segment
        h += [UInt8](repeating: 0xAA, count: trailingPad)
        return h
    }
    static func ipv6(next: UInt8 = 6, segment: [UInt8]) -> [UInt8] {
        var h: [UInt8] = [0x60, 0, 0, 0, UInt8(segment.count >> 8), UInt8(segment.count & 0xff), next, 64]
        h += [UInt8](repeating: 0, count: 15) + [1]   // src ::1
        h += [UInt8](repeating: 0, count: 15) + [2]   // dst ::2
        return h + segment
    }
    static func ethernet(type: UInt16, _ ip: [UInt8]) -> [UInt8] {
        [UInt8](repeating: 0x11, count: 6) + [UInt8](repeating: 0x22, count: 6) + [UInt8(type >> 8), UInt8(type & 0xff)] + ip
    }
    static func vlanEthernet(type: UInt16, _ ip: [UInt8]) -> [UInt8] {
        [UInt8](repeating: 0x11, count: 6) + [UInt8](repeating: 0x22, count: 6) + [0x81, 0x00, 0x00, 0x01, UInt8(type >> 8), UInt8(type & 0xff)] + ip
    }
    static func bsdLoopback(family: UInt32, _ ip: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: family) { Array($0) } + ip   // host byte order, like DLT_NULL
    }
}

@Suite struct PacketDecoderTests {
    let payload = Array("#TMA:B:hi\r\n".utf8)

    @Test func ethernetIPv4() {
        let f = Frames.ethernet(type: 0x0800, Frames.ipv4(segment: Frames.tcp(payload: payload)))
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB, packet: f) == payload)
    }

    @Test func ethernetIPv4WithTcpOptionsAndEthernetPadding() {
        let seg = Frames.tcp(payload: payload, dataOffsetWords: 6, options: [1, 1, 1, 1])
        let f = Frames.ethernet(type: 0x0800, Frames.ipv4(segment: seg, trailingPad: 6))
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB, packet: f) == payload)
    }

    @Test func vlanTaggedEthernetIPv6() {
        let f = Frames.vlanEthernet(type: 0x86DD, Frames.ipv6(segment: Frames.tcp(payload: payload)))
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB, packet: f) == payload)
    }

    @Test func bsdLoopbackIPv4AndIPv6() {
        let v4 = Frames.bsdLoopback(family: 2, Frames.ipv4(segment: Frames.tcp(payload: payload)))
        let v6 = Frames.bsdLoopback(family: 30, Frames.ipv6(segment: Frames.tcp(payload: payload)))
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltNull, packet: v4) == payload)
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltNull, packet: v6) == payload)
    }

    @Test func rawIP() {
        let f = Frames.ipv4(segment: Frames.tcp(payload: payload))
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltRaw, packet: f) == payload)
    }

    @Test func rejectsNonTcpEmptyPayloadTruncatedAndUnknownLinkTypes() {
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB,
                                         packet: Frames.ethernet(type: 0x0800, Frames.ipv4(proto: 17, segment: Frames.tcp(payload: payload)))) == nil)
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB,
                                         packet: Frames.ethernet(type: 0x0800, Frames.ipv4(segment: Frames.tcp(payload: [])))) == nil)
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB,
                                         packet: Frames.ethernet(type: 0x0806, [0, 1, 2, 3])) == nil)
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB, packet: [0x11, 0x22]) == nil)
        #expect(PacketDecoder.tcpPayload(linkType: PacketDecoder.dltEN10MB,
                                         packet: Frames.ethernet(type: 0x0800, Array(Frames.ipv4(segment: Frames.tcp(payload: payload)).prefix(30)))) == nil)
        #expect(PacketDecoder.tcpPayload(linkType: 999, packet: Frames.ipv4(segment: Frames.tcp(payload: payload))) == nil)
    }
}
