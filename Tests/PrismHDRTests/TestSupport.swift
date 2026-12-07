import Foundation
import os
@testable import PrismHDRCore

// shared fixtures + fakes for the core tests. the live byte dumps below were captured read-only from the
// real 4k x (ps5 at 2160p60 hdr10) so the parsers get checked against what the card actually sends,
// not just against what the specs say it should send

enum LiveCapture {
    // AT_HdmiRX_GetRawTimingInfo payload, 40 bytes
    static let timing: [UInt8] = [
        0x30, 0x00, 0xCA, 0x08, 0x30, 0x11, 0x70, 0x08, 0x00, 0x0F, 0x52, 0x00, 0x80, 0x01, 0x69, 0x17,
        0xAC, 0x34, 0x10, 0x0A, 0x00, 0x58, 0x00, 0x01, 0x02, 0x00, 0x02, 0x09, 0x06, 0x03, 0x40, 0x1F,
        0x78, 0x25, 0x5D, 0x23, 0x07, 0x21, 0xFB, 0x04,
    ]

    // AT_System_Get_HDRmetadata_cmd payload: packed [87 01 1a eotf smd ...], no checksum byte. the ps5
    // doesn't fill in mastering data at all, just says "pq"
    static let drm: [UInt8] = [
        0x87, 0x01, 0x1A, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x1F,
    ]

    // AT_Get_HdmiRX_AVI_Infoframe payload: this one *does* carry a checksum at byte 3
    static let avi: [UInt8] = [
        0x82, 0x02, 0x0D, 0x7E, 0x00, 0xE8, 0x68, 0x61, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    ]

    // AT_HdmiRX_Get_SPD payload, packed like drm: vendor @3, product @11, source type @27
    static let spd: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = 0x83
        bytes[1] = 0x01
        bytes[2] = 0x19
        for (i, c) in "SCEI".utf8.enumerated() { bytes[3 + i] = c }
        for (i, c) in "PS5".utf8.enumerated() { bytes[11 + i] = c }
        bytes[27] = 0x08
        return bytes
    }()

    // AT_Get_System_Info, ascii + zero padding
    static let firmware: [UInt8] = Array("DB2059#1097".utf8) + [0, 0, 0, 0, 0]
}

// builds a card reply around a payload: [a1][len][00][00][payload...][lrc]
func makeReply(_ payload: [UInt8]) -> [UInt8] {
    var packet: [UInt8] = [ATPacket.header, UInt8((payload.count + 2) & 0x7F), 0x00, 0x00]
    packet.append(contentsOf: payload)
    packet.append(ATPacket.lrc(packet))
    return packet
}

func makeNACK() -> [UInt8] {
    var packet: [UInt8] = [ATPacket.nackHeader, 0x02, 0x00, 0x00, 0x00]
    packet[4] = ATPacket.lrc(packet[0..<4])
    return packet
}

// fake uvc xu that plays back one scripted exchange per SET_CUR(cs=1), so tests can line up
// "slow card", "nack then ok", "elgato studio stole our reply" etc w/o real hardware
final class ScriptedTransport: UVCExtensionUnitTransport {
    struct Exchange {
        var emptyPolls = 0 // cs=2 reads that come back 0 before the reply shows up
        var reply: [UInt8]
    }

    var exchanges: [Exchange]
    var failWith: ATProtocolError?
    // the next n reply reads come back 2 bytes short of what the length prefix promised (torn usb read)
    var tornReads = 0
    private(set) var sentPackets: [[UInt8]] = []
    private(set) var sentLengthPrefixes: [[UInt8]] = []
    private(set) var lengthReads = 0
    private var current: Exchange?
    private var pollsLeft = 0

    init(_ exchanges: [Exchange] = []) {
        self.exchanges = exchanges
    }

    func setCurrent(selector: UInt8, data: [UInt8]) throws(ATProtocolError) {
        if let failWith { throw failWith }
        switch selector {
        case UVCRequest.lengthSelector:
            sentLengthPrefixes.append(data)
        case UVCRequest.dataSelector:
            sentPackets.append(data)
            current = exchanges.isEmpty ? nil : exchanges.removeFirst()
            pollsLeft = current?.emptyPolls ?? 0
        default:
            break
        }
    }

    func getCurrent(selector: UInt8, length: Int) throws(ATProtocolError) -> [UInt8] {
        if let failWith { throw failWith }
        if selector == UVCRequest.lengthSelector {
            lengthReads += 1
            // no scripted exchange == a card that never answers
            guard let current else { return [0, 0] }
            if pollsLeft > 0 {
                pollsLeft -= 1
                return [0, 0]
            }
            return ATPacket.lengthPrefix(for: current.reply)
        }
        let reply = Array((current?.reply ?? []).prefix(length))
        if tornReads > 0 {
            tornReads -= 1
            return Array(reply.dropLast(2))
        }
        return reply
    }
}

// records every sleep the transaction asks for instead of actually sleeping, keeps the suite instant
final class SleepRecorder: Sendable {
    private let log = OSAllocatedUnfairLock<[Duration]>(initialState: [])

    var sleeps: [Duration] { log.withLock { $0 } }

    var closure: @Sendable (Duration) -> Void {
        { [log] duration in log.withLock { $0.append(duration) } }
    }
}

func isClose(_ a: Double, _ b: Double, tolerance: Double = 1e-6) -> Bool {
    abs(a - b) <= tolerance
}

func isClose(_ a: SIMD3<Double>, _ b: SIMD3<Double>, tolerance: Double = 1e-4) -> Bool {
    abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
}
