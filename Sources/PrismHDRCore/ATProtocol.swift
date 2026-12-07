import Foundation

// realtek rtd2801 "AT" command protocol as spoken by the elgato 4k x over uvc extension unit 4
//
// wire format (all verified live against a 4k x rev.2):
//   [0xA1] [len] [0x00] [0x00] [cmd u32 le] [args...] [lrc]
//   len = (dataLen + 2) & 0x7f where dataLen = 4 + args.count
//   lrc = two's complement of the 8 bit sum of every preceding byte, so the whole packet sums to 0
//
// send sequence: SET_CUR cs=2 (u16 le total length) -> SET_CUR cs=1 (packet) -> poll GET_CUR cs=2
// for the response length -> GET_CUR cs=1 for the response. 0xA0 in byte 0 is a nack (usually
// elgato studio talking to the card at the same time), so we just back off + retry

// MARK: - command ids

public enum ATCommandID: UInt32, Sendable, CaseIterable, CustomStringConvertible {
    case setHDRP010OnOff = 0x1d
    case setHDRNV12OnOff = 0x1e
    case setHDR2SDROnOff = 0x1f
    case getSystemInfo = 0x23
    case getCableConnect = 0x36
    case getRawTimingInfo = 0x37
    case getVideoStable = 0x38
    case getSPD = 0x4b
    case getHDRMetadata = 0x65
    case getHDR2SDRStatus = 0x76
    case getVTEM = 0x7d
    case getHDR2SDROnOffStatus = 0x90
    case getColorRangeSetting = 0x91
    case getAVIInfoFrame = 0x92

    // the firmware's own names, nice for logs + the diagnostics panel
    public var firmwareName: String {
        switch self {
        case .setHDRP010OnOff: "AT_UVC_Set_HDR_P010_OnOff"
        case .setHDRNV12OnOff: "AT_UVC_Set_HDR_NV12_OnOff"
        case .setHDR2SDROnOff: "AT_HDR2SDR_OnOff"
        case .getSystemInfo: "AT_Get_System_Info"
        case .getCableConnect: "AT_HdmiRX_Get_Cable_Connect"
        case .getRawTimingInfo: "AT_HdmiRX_GetRawTimingInfo"
        case .getVideoStable: "AT_HdmiRX_Get_VideoStable"
        case .getSPD: "AT_HdmiRX_Get_SPD"
        case .getHDRMetadata: "AT_System_Get_HDRmetadata_cmd"
        case .getHDR2SDRStatus: "AT_HDR2SDR_Status"
        case .getVTEM: "AT_Get_HdmiRX_VTEM"
        case .getHDR2SDROnOffStatus: "AT_Get_HDR2SDR_OnOff_Status"
        case .getColorRangeSetting: "AT_Get_ColorRange_Setting"
        case .getAVIInfoFrame: "AT_Get_HdmiRX_AVI_Infoframe"
        }
    }

    // anything that flips card state. the ui only sends these on explicit user action (or the
    // auto disable tonemap pref) so we never surprise anyone
    public var isMutating: Bool {
        switch self {
        case .setHDRP010OnOff, .setHDRNV12OnOff, .setHDR2SDROnOff: true
        default: false
        }
    }

    public var description: String {
        String(format: "%@ (0x%02X)", firmwareName, rawValue)
    }

    // the card has exactly one response mailbox, so when elgato studio is polling at the same time we
    // can end up reading *its* reply (seen live: asking for timing and getting the spd packet back)
    // every getter has a very recognisable reply shape, so anything that doesn't fit gets retried
    public func acceptsPayload(_ payload: [UInt8]) -> Bool {
        // "no infoframe" replies are zero filled at full size, a 4 byte zero blob is a flag reply
        let allZero = payload.count >= 8 && !payload.contains { $0 != 0 }
        switch self {
        case .setHDRP010OnOff, .setHDRNV12OnOff, .setHDR2SDROnOff:
            return true
        case .getSystemInfo:
            return !payload.isEmpty && payload.first != 0
                && payload.allSatisfy { $0 == 0 || (0x20...0x7E).contains($0) }
        case .getCableConnect, .getVideoStable, .getHDR2SDRStatus, .getHDR2SDROnOffStatus:
            // u32 le booleans, anything above 1 is somebody else's reply
            return payload.count == 4 && (payload.uint32LE(at: 0) ?? 2) <= 1
        case .getColorRangeSetting:
            return payload.count == 4
        case .getRawTimingInfo:
            return payload.count >= 16 && !Self.looksLikeInfoFrame(payload)
        case .getHDRMetadata:
            // the 4k x's packed AT_DRM_INFO_T: type 0x87, version 1, a sane declared length
            return allZero || HDMIInfoFrameParser.isPackedInfoFrame(payload, type: HDMIInfoFrameParser.drmType,
                                                                    lengths: HDMIInfoFrameParser.drmPayloadLengths)
        case .getAVIInfoFrame:
            return allZero || (payload.count >= 8 && payload[0] & 0x7F == 0x02)
        case .getSPD:
            return allZero || HDMIInfoFrameParser.isPackedInfoFrame(payload, type: HDMIInfoFrameParser.spdType,
                                                                    lengths: HDMIInfoFrameParser.spdPayloadLengths)
        case .getVTEM:
            // a real vtem, or the card's "no vtem" reply (zero emp header). a 40 byte timing reply that
            // landed here is neither, so it gets retried instead of decoding as vrr at 850 hz
            return HDMIInfoFrameParser.classifyVTEM(payload) != .invalid
        }
    }

    static func looksLikeInfoFrame(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 3 else { return false }
        let types: Set<UInt8> = [0x02, 0x03, 0x07]
        return payload[0] & 0x80 != 0 && types.contains(payload[0] & 0x7F) && (1...4).contains(payload[1])
    }
}

// MARK: - errors

public enum ATProtocolError: Error, Equatable, Sendable, CustomStringConvertible {
    case argumentsTooLong(Int)
    case transport(code: Int32, stage: String)
    case timeout
    case nack(attempts: Int)
    case invalidResponseLength(Int)
    case badHeader(UInt8)
    case checksumMismatch(sum: UInt8)
    case deviceNotFound
    case notConnected
    case mismatchedResponse
    case lengthMismatch(declared: Int, actual: Int)
    case shortTransfer(expected: Int, actual: Int)
    case deadlineExceeded
    case shuttingDown
    case identityMismatch

    public var description: String {
        switch self {
        case .argumentsTooLong(let count): "argument block too long (\(count) bytes)"
        case .transport(let code, let stage): String(format: "usb %@ failed (0x%08X)", stage, UInt32(bitPattern: code))
        case .timeout: "card didn't answer in time"
        case .nack(let attempts): "card kept nacking (\(attempts) tries) - is elgato studio polling it?"
        case .invalidResponseLength(let length): "weird response length \(length)"
        case .badHeader(let byte): String(format: "bad response header 0x%02X", byte)
        case .checksumMismatch(let sum): String(format: "response checksum off by 0x%02X", sum)
        case .deviceNotFound: "elgato 4k x not found on usb"
        case .notConnected: "usb controller not connected"
        case .mismatchedResponse: "got a reply meant for someone else (elgato studio polling?)"
        case .lengthMismatch(let declared, let actual): "reply says \(declared) bytes but \(actual) arrived"
        case .shortTransfer(let expected, let actual): "usb moved \(actual) of \(expected) bytes"
        case .deadlineExceeded: "ran out of time (quitting?)"
        case .shuttingDown: "prismhdr is quitting, card left alone"
        case .identityMismatch: "a different card is attached now, not touching it"
        }
    }
}

// MARK: - uvc request constants

public enum UVCRequest {
    public static let setCurRequestType: UInt8 = 0x21 // host->device, class, interface
    public static let getCurRequestType: UInt8 = 0xA1 // device->host, class, interface
    public static let setCur: UInt8 = 0x01
    public static let getCur: UInt8 = 0x81

    public static let extensionUnitID: UInt8 = 4
    public static let controlInterface: UInt8 = 0

    // control selectors on xu4
    public static let dataSelector: UInt8 = 1
    public static let lengthSelector: UInt8 = 2

    public static var wIndex: UInt16 { UInt16(extensionUnitID) << 8 | UInt16(controlInterface) }

    public static func wValue(selector: UInt8) -> UInt16 { UInt16(selector) << 8 }
}

// MARK: - packet building

public enum ATPacket {
    public static let header: UInt8 = 0xA1
    public static let nackHeader: UInt8 = 0xA0

    // byte 1 is 7 bits wide and holds dataLen + 2, so dataLen tops out at 0x7d
    public static let maxArgumentLength = 0x7d - 4

    public static let maxResponseLength = 512
    // empty setter acks on the 4k x are 3 bytes [0xA1, 0x00, 0x5F], payload replies are 5+
    public static let minResponseLength = 3

    // two's complement of the 8 bit sum -> whole packet sums to zero
    public static func lrc<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        0 &- checksum8(bytes)
    }

    public static func checksum8<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        bytes.reduce(UInt8(0)) { $0 &+ $1 }
    }

    public static func build(command: UInt32, arguments: [UInt8] = []) throws(ATProtocolError) -> [UInt8] {
        guard arguments.count <= maxArgumentLength else {
            throw .argumentsTooLong(arguments.count)
        }
        let dataLength = 4 + arguments.count
        var packet: [UInt8] = []
        packet.reserveCapacity(dataLength + 5)
        packet.append(header)
        packet.append(UInt8((dataLength + 2) & 0x7F))
        packet.append(0x00)
        packet.append(0x00)
        packet.append(UInt8(truncatingIfNeeded: command))
        packet.append(UInt8(truncatingIfNeeded: command >> 8))
        packet.append(UInt8(truncatingIfNeeded: command >> 16))
        packet.append(UInt8(truncatingIfNeeded: command >> 24))
        packet.append(contentsOf: arguments)
        packet.append(lrc(packet))
        return packet
    }

    public static func build(_ command: ATCommandID, arguments: [UInt8] = []) throws(ATProtocolError) -> [UInt8] {
        try build(command: command.rawValue, arguments: arguments)
    }

    // the length prefix sent on cs=2 before the packet itself
    public static func lengthPrefix(for packet: [UInt8]) -> [UInt8] {
        let length = UInt16(truncatingIfNeeded: packet.count)
        return [UInt8(length & 0xFF), UInt8(length >> 8)]
    }
}

// MARK: - responses

public struct ATResponse: Sendable, Equatable {
    public let raw: [UInt8]

    // payload is everything between the 4 byte header and the trailing lrc (empty on 3 byte acks)
    public var payload: [UInt8] {
        guard raw.count >= 5 else { return [] }
        return Array(raw[4..<(raw.count - 1)])
    }

    public init(raw: [UInt8]) {
        self.raw = raw
    }

    public enum Validation: Equatable, Sendable {
        case valid(ATResponse)
        case nack
        case invalid(ATProtocolError)
    }

    // byte 1 carries (total - 3) & 0x7f, same rule the request side uses (dataLen + 2)
    public static func declaredTotalMatches(_ raw: [UInt8]) -> Bool {
        guard raw.count >= 2 else { return false }
        return Int(raw[1] & 0x7F) == (raw.count - 3) & 0x7F
    }

    public static func validate(_ raw: [UInt8]) -> Validation {
        let validLength = raw.count == ATPacket.minResponseLength
            || (raw.count >= 5 && raw.count <= ATPacket.maxResponseLength)
        guard validLength else {
            // a short packet that still starts w/ 0xA0 is a nack too
            if let first = raw.first, first == ATPacket.nackHeader { return .nack }
            return .invalid(.invalidResponseLength(raw.count))
        }
        if raw[0] == ATPacket.nackHeader {
            return .nack
        }
        guard raw[0] == ATPacket.header else {
            return .invalid(.badHeader(raw[0]))
        }
        let sum = ATPacket.checksum8(raw)
        guard sum == 0 else {
            return .invalid(.checksumMismatch(sum: sum))
        }
        // a checksum only proves the bytes are self consistent. the internal length has to agree w/ what
        // actually arrived too, or a truncated / spliced reply could still pass
        guard declaredTotalMatches(raw) else {
            return .invalid(.lengthMismatch(declared: Int(raw[1] & 0x7F) + 3, actual: raw.count))
        }
        return .valid(ATResponse(raw: raw))
    }
}

// MARK: - transport + transaction engine

// whatever can do uvc SET_CUR / GET_CUR on the extension unit. the real one is IOKit, tests use a fake
public protocol UVCExtensionUnitTransport: AnyObject {
    func setCurrent(selector: UInt8, data: [UInt8]) throws(ATProtocolError)
    func getCurrent(selector: UInt8, length: Int) throws(ATProtocolError) -> [UInt8]
}

// a monotonic cutoff for a whole operation. dynamic so a quit that starts mid poll can pull it in
public struct ATDeadline: Sendable {
    private let resolve: @Sendable () -> ContinuousClock.Instant?

    public init(_ resolve: @escaping @Sendable () -> ContinuousClock.Instant?) {
        self.resolve = resolve
    }

    public static let none = ATDeadline { nil }

    public static func at(_ instant: ContinuousClock.Instant) -> ATDeadline {
        ATDeadline { instant }
    }

    public var instant: ContinuousClock.Instant? { resolve() }

    // nil == no deadline, zero == already blown
    public var remaining: Duration? {
        guard let instant else { return nil }
        let left = instant - ContinuousClock.now
        return left > .zero ? left : .zero
    }

    public var isExpired: Bool { remaining == .zero }

    // the earlier of two deadlines
    public func capped(by other: ATDeadline) -> ATDeadline {
        ATDeadline { [self] in
            switch (self.instant, other.instant) {
            case (nil, nil): nil
            case (let a?, nil): a
            case (nil, let b?): b
            case (let a?, let b?): min(a, b)
            }
        }
    }
}

// runs one full at command round trip. pure logic w/ an injectable sleep so the tests can drive
// nack retries + slow responses w/o actually waiting
public struct ATTransaction: Sendable {
    public var pollInterval: Duration
    public var responseTimeout: Duration
    public var maxRetries: Int
    public var retryBackoff: Duration
    public var sleep: @Sendable (Duration) -> Void

    public init(pollInterval: Duration = .milliseconds(10),
                responseTimeout: Duration = .milliseconds(250),
                maxRetries: Int = 3,
                retryBackoff: Duration = .milliseconds(25),
                sleep: @escaping @Sendable (Duration) -> Void = ATTransaction.threadSleep) {
        self.pollInterval = pollInterval
        self.responseTimeout = responseTimeout
        self.maxRetries = maxRetries
        self.retryBackoff = retryBackoff
        self.sleep = sleep
    }

    public static let threadSleep: @Sendable (Duration) -> Void = { duration in
        let (seconds, attoseconds) = duration.components
        Thread.sleep(forTimeInterval: Double(seconds) + Double(attoseconds) / 1e18)
    }

    var maxPolls: Int {
        let interval = max(pollInterval / .microseconds(1), 1)
        return max(Int((responseTimeout / .microseconds(1)) / interval), 1)
    }

    // typed command flavour also checks the reply shape so cross-talk gets retried
    public func perform(_ command: ATCommandID,
                        arguments: [UInt8] = [],
                        on transport: some UVCExtensionUnitTransport,
                        deadline: ATDeadline = .none) throws(ATProtocolError) -> ATResponse {
        try perform(command: command.rawValue, arguments: arguments, on: transport, deadline: deadline) { command.acceptsPayload($0.payload) }
    }

    public func perform(command: UInt32,
                        arguments: [UInt8] = [],
                        on transport: some UVCExtensionUnitTransport,
                        deadline: ATDeadline = .none,
                        accept: (ATResponse) -> Bool = { _ in true }) throws(ATProtocolError) -> ATResponse {
        let packet = try ATPacket.build(command: command, arguments: arguments)
        var lastError: ATProtocolError = .timeout
        var attempt = 0
        while attempt <= maxRetries {
            if attempt > 0 {
                // exponential-ish backoff so we slot in between elgato studio's own polls
                try nap(retryBackoff * (1 << (attempt - 1)), deadline: deadline)
            }
            try checkDeadline(deadline)
            attempt += 1
            do throws(ATProtocolError) {
                switch try roundTrip(packet: packet, on: transport, deadline: deadline) {
                case .valid(let response):
                    if accept(response) {
                        return response
                    }
                    lastError = .mismatchedResponse
                case .nack:
                    lastError = .nack(attempts: attempt)
                case .invalid(let error):
                    lastError = error
                }
            } catch {
                // transport errors mean the device is gone or wedged, retrying won't help. same for a blown
                // deadline, the caller wants out
                switch error {
                case .transport, .deadlineExceeded, .shortTransfer: throw error
                default: lastError = error
                }
            }
        }
        throw lastError
    }

    private func checkDeadline(_ deadline: ATDeadline) throws(ATProtocolError) {
        if deadline.isExpired { throw .deadlineExceeded }
    }

    // never sleeps past the deadline, and bails once it's gone
    private func nap(_ duration: Duration, deadline: ATDeadline) throws(ATProtocolError) {
        guard let remaining = deadline.remaining else {
            sleep(duration)
            return
        }
        guard remaining > .zero else { throw .deadlineExceeded }
        sleep(min(duration, remaining))
        try checkDeadline(deadline)
    }

    private func roundTrip(packet: [UInt8], on transport: some UVCExtensionUnitTransport, deadline: ATDeadline) throws(ATProtocolError) -> ATResponse.Validation {
        try transport.setCurrent(selector: UVCRequest.lengthSelector, data: ATPacket.lengthPrefix(for: packet))
        try transport.setCurrent(selector: UVCRequest.dataSelector, data: packet)

        for poll in 0..<maxPolls {
            try checkDeadline(deadline)
            let lengthBytes = try transport.getCurrent(selector: UVCRequest.lengthSelector, length: 2)
            if lengthBytes.count >= 2 {
                let responseLength = Int(lengthBytes[0]) | Int(lengthBytes[1]) << 8
                if responseLength > 0 && responseLength <= ATPacket.maxResponseLength {
                    let response = try transport.getCurrent(selector: UVCRequest.dataSelector, length: responseLength)
                    // the card promised responseLength bytes, anything else is a torn read
                    guard response.count == responseLength else {
                        return .invalid(.lengthMismatch(declared: responseLength, actual: response.count))
                    }
                    return ATResponse.validate(response)
                }
            }
            if poll + 1 < maxPolls {
                try nap(pollInterval, deadline: deadline)
            }
        }
        throw .timeout
    }
}

// MARK: - little endian helpers shared by the parsers

public extension Array where Element == UInt8 {
    // overflow safe: offset + width can't wrap (offset may be Int.max), so compare against count - width
    func hasBytes(at offset: Int, width: Int) -> Bool {
        offset >= 0 && width >= 0 && count >= width && offset <= count - width
    }

    func uint16LE(at offset: Int) -> UInt16? {
        guard hasBytes(at: offset, width: 2) else { return nil }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint16BE(at offset: Int) -> UInt16? {
        guard hasBytes(at: offset, width: 2) else { return nil }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    func uint32LE(at offset: Int) -> UInt32? {
        guard hasBytes(at: offset, width: 4) else { return nil }
        return UInt32(self[offset])
            | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16
            | UInt32(self[offset + 3]) << 24
    }

    func byte(at offset: Int) -> UInt8? {
        guard hasBytes(at: offset, width: 1) else { return nil }
        return self[offset]
    }

    var hexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
