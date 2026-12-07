import Testing
@testable import PrismHDRCore

// realtek rtd2801 "AT" command framing over the 4k x's uvc extension unit 4

@Suite("AT packet framing")
struct ATPacketFramingTests {
    @Test("hdr2sdr off packet is byte exact")
    func hdr2sdrOffPacket() throws {
        let packet = try ATPacket.build(.setHDR2SDROnOff, arguments: [0])
        // a1 | (4 cmd + 1 arg + 2) | 00 00 | 1f 00 00 00 | 00 | lrc
        #expect(packet == [0xA1, 0x07, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00, 0x00, 0x39])
        #expect(ATPacket.checksum8(packet) == 0)
    }

    @Test("hdr2sdr on packet differs only in arg + lrc")
    func hdr2sdrOnPacket() throws {
        let packet = try ATPacket.build(.setHDR2SDROnOff, arguments: [1])
        #expect(packet == [0xA1, 0x07, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00, 0x01, 0x38])
        #expect(ATPacket.checksum8(packet) == 0)
    }

    @Test("no-arg getter is 9 bytes")
    func systemInfoPacket() throws {
        let packet = try ATPacket.build(.getSystemInfo)
        #expect(packet.count == 9)
        #expect(packet == [0xA1, 0x06, 0x00, 0x00, 0x23, 0x00, 0x00, 0x00, 0x36])
        #expect(ATPacket.checksum8(packet) == 0)
    }

    @Test("command id goes out little endian")
    func commandIsLittleEndian() throws {
        let packet = try ATPacket.build(command: 0x1234_5678)
        #expect(Array(packet[4..<8]) == [0x78, 0x56, 0x34, 0x12])
    }

    @Test("lrc zeroes the 8 bit sum of every packet", arguments: ATCommandID.allCases)
    func lrcZeroesSum(command: ATCommandID) throws {
        let args: [UInt8] = command.isMutating ? [1] : (command == .getColorRangeSetting ? [0x01] : [])
        let packet = try ATPacket.build(command, arguments: args)
        #expect(ATPacket.checksum8(packet) == 0)
        #expect(packet.first == ATPacket.header)
        #expect(Int(packet[1]) == (4 + args.count + 2) & 0x7F)
    }

    @Test("lrc handles wraparound")
    func lrcWraparound() {
        #expect(ATPacket.lrc([0xFF, 0x01]) == 0x00)
        #expect(ATPacket.lrc([0x80, 0x80, 0x01]) == 0xFF)
        #expect(ATPacket.lrc([]) == 0x00)
    }

    @Test("length prefix is u16 le of the packet size")
    func lengthPrefix() throws {
        let packet = try ATPacket.build(.setHDR2SDROnOff, arguments: [0])
        #expect(ATPacket.lengthPrefix(for: packet) == [10, 0])
        #expect(ATPacket.lengthPrefix(for: [UInt8](repeating: 0, count: 300)) == [0x2C, 0x01])
    }

    @Test("argument block length is capped")
    func argumentCap() throws {
        let maxed = try ATPacket.build(command: 0x90, arguments: [UInt8](repeating: 0, count: ATPacket.maxArgumentLength))
        #expect(maxed[1] == 0x7F)
        #expect(throws: ATProtocolError.argumentsTooLong(ATPacket.maxArgumentLength + 1)) {
            try ATPacket.build(command: 0x90, arguments: [UInt8](repeating: 0, count: ATPacket.maxArgumentLength + 1))
        }
    }

    @Test("uvc addressing targets xu 4 on interface 0")
    func uvcAddressing() {
        #expect(UVCRequest.wIndex == 0x0400)
        #expect(UVCRequest.wValue(selector: UVCRequest.dataSelector) == 0x0100)
        #expect(UVCRequest.wValue(selector: UVCRequest.lengthSelector) == 0x0200)
        #expect(UVCRequest.setCurRequestType == 0x21)
        #expect(UVCRequest.getCurRequestType == 0xA1)
    }

    @Test("only the three set commands count as mutating")
    func mutatingCommands() {
        let mutating = Set(ATCommandID.allCases.filter(\.isMutating))
        #expect(mutating == [.setHDR2SDROnOff, .setHDRNV12OnOff, .setHDRP010OnOff])
    }
}

@Suite("AT response validation")
struct ATResponseValidationTests {
    @Test("well formed reply validates + exposes its payload")
    func validReply() {
        let raw = makeReply([0x01, 0x00, 0x00, 0x00])
        guard case .valid(let response) = ATResponse.validate(raw) else {
            Issue.record("expected a valid reply")
            return
        }
        #expect(response.payload == [0x01, 0x00, 0x00, 0x00])
    }

    @Test("3 byte empty setter ack from 4k x validates cleanly")
    func emptySetterAck() {
        // captured live from AT_HDR2SDR_OnOff(0) on 4k x fw DB2059#1097
        let ack: [UInt8] = [0xA1, 0x00, 0x5F]
        guard case .valid(let response) = ATResponse.validate(ack) else {
            Issue.record("expected 3 byte empty ack to validate")
            return
        }
        #expect(response.payload.isEmpty)
        #expect(ATResponse.validate([0xA1, 0x01, 0x00, 0x5E]) == .invalid(.invalidResponseLength(4)))
    }

    @Test("a0 header is a nack, even when it's short")
    func nack() {
        #expect(ATResponse.validate(makeNACK()) == .nack)
        #expect(ATResponse.validate([0xA0, 0x00]) == .nack)
    }

    @Test("bad header, bad checksum + weird lengths are invalid")
    func invalid() {
        var corrupted = makeReply([0x01, 0x00, 0x00, 0x00])
        corrupted[4] ^= 0x10
        #expect(ATResponse.validate(corrupted) == .invalid(.checksumMismatch(sum: 0x10)))

        var wrongHeader = makeReply([0x01, 0x00, 0x00, 0x00])
        wrongHeader[0] = 0x55
        #expect(ATResponse.validate(wrongHeader) == .invalid(.badHeader(0x55)))

        #expect(ATResponse.validate([0xA1, 0x00]) == .invalid(.invalidResponseLength(2)))
        #expect(ATResponse.validate([]) == .invalid(.invalidResponseLength(0)))
        #expect(ATResponse.validate([UInt8](repeating: 0, count: 600)) == .invalid(.invalidResponseLength(600)))
    }

    @Test("checksum ok but the length byte disagrees w/ what arrived is invalid")
    func declaredLengthMismatch() {
        // a spliced / truncated reply can still sum to zero, the length byte catches it
        var raw = makeReply([0x01, 0x00, 0x00, 0x00])
        raw[1] = 0x07
        raw[raw.count - 1] = 0
        raw[raw.count - 1] = ATPacket.lrc(raw.dropLast())
        #expect(ATPacket.checksum8(raw) == 0)
        #expect(ATResponse.validate(raw) == .invalid(.lengthMismatch(declared: 10, actual: 9)))
        #expect(ATResponse.declaredTotalMatches(makeReply(LiveCapture.timing)))
        #expect(!ATResponse.declaredTotalMatches([0xA1]))
    }

    @Test("short raw buffers give an empty payload instead of trapping")
    func shortPayload() {
        #expect(ATResponse(raw: [0xA1, 0x02]).payload.isEmpty)
    }
}

@Suite("AT reply shape checks (elgato studio cross talk)")
struct ATReplyShapeTests {
    @Test("flag replies must be a 4 byte 0 or 1")
    func flags() {
        #expect(ATCommandID.getHDR2SDROnOffStatus.acceptsPayload([1, 0, 0, 0]))
        #expect(ATCommandID.getHDR2SDROnOffStatus.acceptsPayload([0, 0, 0, 0]))
        // seen live: hdr2sdr status == 2 was really somebody else's reply
        #expect(!ATCommandID.getHDR2SDRStatus.acceptsPayload([2, 0, 0, 0]))
        #expect(!ATCommandID.getCableConnect.acceptsPayload([1]))
        #expect(!ATCommandID.getVideoStable.acceptsPayload(LiveCapture.avi))
    }

    @Test("timing rejects an infoframe that landed in its mailbox")
    func timingRejectsInfoFrames() {
        #expect(ATCommandID.getRawTimingInfo.acceptsPayload(LiveCapture.timing))
        #expect(!ATCommandID.getRawTimingInfo.acceptsPayload(LiveCapture.spd))
        #expect(!ATCommandID.getRawTimingInfo.acceptsPayload(LiveCapture.drm))
        #expect(!ATCommandID.getRawTimingInfo.acceptsPayload([0x30, 0x00]))
    }

    @Test("infoframe getters only take their own type (or the all zero 'none' reply)")
    func infoFrameTypes() {
        let none = [UInt8](repeating: 0, count: 32)
        #expect(ATCommandID.getHDRMetadata.acceptsPayload(LiveCapture.drm))
        #expect(ATCommandID.getHDRMetadata.acceptsPayload(none))
        #expect(!ATCommandID.getHDRMetadata.acceptsPayload(LiveCapture.avi))

        #expect(ATCommandID.getAVIInfoFrame.acceptsPayload(LiveCapture.avi))
        #expect(!ATCommandID.getAVIInfoFrame.acceptsPayload(LiveCapture.drm))

        #expect(ATCommandID.getSPD.acceptsPayload(LiveCapture.spd))
        #expect(ATCommandID.getSPD.acceptsPayload(none))
        #expect(!ATCommandID.getSPD.acceptsPayload(LiveCapture.timing))
        // a 4 byte zero blob is a flag reply, never a "no infoframe" answer
        #expect(!ATCommandID.getSPD.acceptsPayload([0, 0, 0, 0]))
    }

    @Test("system info has to look like printable firmware text")
    func systemInfo() {
        #expect(ATCommandID.getSystemInfo.acceptsPayload(LiveCapture.firmware))
        #expect(!ATCommandID.getSystemInfo.acceptsPayload(LiveCapture.drm))
        #expect(!ATCommandID.getSystemInfo.acceptsPayload([]))
    }
}

@Suite("AT transaction engine")
struct ATTransactionTests {
    private func transaction(retries: Int = 3, recorder: SleepRecorder) -> ATTransaction {
        ATTransaction(pollInterval: .milliseconds(10),
                      responseTimeout: .milliseconds(250),
                      maxRetries: retries,
                      retryBackoff: .milliseconds(25),
                      sleep: recorder.closure)
    }

    @Test("happy path: length prefix, packet, poll, read")
    func happyPath() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(reply: makeReply([1, 0, 0, 0]))])
        let expectedPacket = try ATPacket.build(.getHDR2SDROnOffStatus)
        let response = try transaction(recorder: recorder).perform(.getHDR2SDROnOffStatus, on: transport)

        #expect(response.payload == [1, 0, 0, 0])
        #expect(transport.sentPackets == [expectedPacket])
        #expect(transport.sentLengthPrefixes == [[9, 0]])
        #expect(transport.lengthReads == 1)
        #expect(recorder.sleeps.isEmpty)
    }

    @Test("slow card: keeps polling cs=2 until the reply length shows up")
    func delayedReply() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(emptyPolls: 4, reply: makeReply(LiveCapture.timing))])
        let response = try transaction(recorder: recorder).perform(.getRawTimingInfo, on: transport)

        #expect(response.payload == LiveCapture.timing)
        #expect(transport.lengthReads == 5)
        #expect(recorder.sleeps == Array(repeating: .milliseconds(10), count: 4))
    }

    @Test("nack then ok: retries after a backoff + resends the same packet")
    func nackThenSuccess() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([
            .init(reply: makeNACK()),
            .init(reply: makeNACK()),
            .init(reply: makeReply([0, 0, 0, 0])),
        ])
        let response = try transaction(recorder: recorder).perform(.getCableConnect, on: transport)

        #expect(response.payload == [0, 0, 0, 0])
        #expect(transport.sentPackets.count == 3)
        #expect(Set(transport.sentPackets).count == 1)
        // exponential backoff between attempts
        #expect(recorder.sleeps == [.milliseconds(25), .milliseconds(50)])
    }

    @Test("permanent nack gives up after max retries")
    func nackForever() {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport(Array(repeating: .init(reply: makeNACK()), count: 10))
        #expect(throws: ATProtocolError.nack(attempts: 4)) {
            try transaction(recorder: recorder).perform(.getVTEM, on: transport)
        }
        #expect(transport.sentPackets.count == 4)
        #expect(recorder.sleeps == [.milliseconds(25), .milliseconds(50), .milliseconds(100)])
    }

    @Test("silent card times out after responseTimeout worth of polls")
    func timeout() {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport()
        #expect(throws: ATProtocolError.timeout) {
            try transaction(retries: 0, recorder: recorder).perform(.getSystemInfo, on: transport)
        }
        // 250 ms / 10 ms
        #expect(transport.lengthReads == 25)
        #expect(recorder.sleeps.count == 24)
    }

    @Test("someone else's reply gets retried, then accepted when ours arrives")
    func mismatchedThenOurs() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([
            .init(reply: makeReply(LiveCapture.spd)),
            .init(reply: makeReply(LiveCapture.timing)),
        ])
        let response = try transaction(recorder: recorder).perform(.getRawTimingInfo, on: transport)
        #expect(response.payload == LiveCapture.timing)
        #expect(transport.sentPackets.count == 2)
    }

    @Test("only ever getting cross talk surfaces as mismatchedResponse")
    func mismatchedForever() {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport(Array(repeating: .init(reply: makeReply(LiveCapture.drm)), count: 10))
        #expect(throws: ATProtocolError.mismatchedResponse) {
            try transaction(recorder: recorder).perform(.getAVIInfoFrame, on: transport)
        }
    }

    @Test("corrupted reply is retried like a nack")
    func corruptedThenOK() throws {
        let recorder = SleepRecorder()
        var corrupted = makeReply([1, 0, 0, 0])
        corrupted[5] = 0x44
        let transport = ScriptedTransport([.init(reply: corrupted), .init(reply: makeReply([1, 0, 0, 0]))])
        let response = try transaction(recorder: recorder).perform(.getVideoStable, on: transport)
        #expect(response.payload == [1, 0, 0, 0])
    }

    @Test("torn read (fewer bytes than the length prefix promised) is retried, never decoded")
    func tornRead() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(reply: makeReply([1, 0, 0, 0])), .init(reply: makeReply([1, 0, 0, 0]))])
        transport.tornReads = 1
        let response = try transaction(recorder: recorder).perform(.getVideoStable, on: transport)
        #expect(response.payload == [1, 0, 0, 0])
        #expect(transport.sentPackets.count == 2)

        let alwaysTorn = ScriptedTransport(Array(repeating: .init(reply: makeReply([1, 0, 0, 0])), count: 4))
        alwaysTorn.tornReads = 4
        #expect(throws: ATProtocolError.lengthMismatch(declared: 9, actual: 7)) {
            try transaction(recorder: recorder).perform(.getVideoStable, on: alwaysTorn)
        }
    }

    @Test("a blown deadline stops before touching the card")
    func expiredDeadline() {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(reply: makeReply([1, 0, 0, 0]))])
        let past = ATDeadline.at(.now - .seconds(1))
        #expect(past.isExpired)
        #expect(throws: ATProtocolError.deadlineExceeded) {
            try transaction(recorder: recorder).perform(.getVideoStable, on: transport, deadline: past)
        }
        #expect(transport.sentPackets.isEmpty)
    }

    @Test("deadlines: none never expires, capped picks the earlier one")
    func deadlineMath() throws {
        #expect(ATDeadline.none.remaining == nil)
        #expect(!ATDeadline.none.isExpired)
        let soon = ContinuousClock.now + .seconds(1)
        let later = soon + .seconds(5)
        #expect(ATDeadline.at(later).capped(by: .at(soon)).instant == soon)
        #expect(ATDeadline.none.capped(by: .at(later)).instant == later)
        #expect(ATDeadline.at(soon).capped(by: .none).instant == soon)
        let remaining = try #require(ATDeadline.at(later).remaining)
        #expect(remaining > .seconds(5) && remaining <= .seconds(6))
    }

    @Test("usb transport errors bail out immediately, no retries")
    func transportErrorNotRetried() {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(reply: makeReply([1, 0, 0, 0]))])
        let failure = ATProtocolError.transport(code: -536_870_163, stage: "SET_CUR")
        transport.failWith = failure
        #expect(throws: failure) {
            try transaction(recorder: recorder).perform(.getCableConnect, on: transport)
        }
        #expect(recorder.sleeps.isEmpty)
    }

    @Test("raw perform w/o a shape check takes whatever valid reply comes back")
    func untypedPerform() throws {
        let recorder = SleepRecorder()
        let transport = ScriptedTransport([.init(reply: makeReply([0xDE, 0xAD]))])
        let response = try transaction(recorder: recorder).perform(command: 0x90, on: transport)
        #expect(response.payload == [0xDE, 0xAD])
    }

    @Test("max polls never drops to zero, even w/ silly intervals")
    func maxPollsFloor() {
        let tx = ATTransaction(pollInterval: .seconds(1), responseTimeout: .milliseconds(1))
        #expect(tx.maxPolls == 1)
    }

    @Test("error descriptions are human readable")
    func descriptions() {
        #expect(ATProtocolError.nack(attempts: 4).description.contains("4 tries"))
        #expect(ATProtocolError.transport(code: -536_870_163, stage: "GET_CUR").description == "usb GET_CUR failed (0xE00002ED)")
        #expect(ATCommandID.setHDR2SDROnOff.description == "AT_HDR2SDR_OnOff (0x1F)")
    }
}

@Suite("little endian helpers")
struct ByteHelperTests {
    @Test func readsAndBoundsChecks() {
        let bytes: [UInt8] = [0x34, 0x12, 0x78, 0x56]
        #expect(bytes.uint16LE(at: 0) == 0x1234)
        #expect(bytes.uint32LE(at: 0) == 0x5678_1234)
        #expect(bytes.uint16LE(at: 3) == nil)
        #expect(bytes.uint32LE(at: 1) == nil)
        #expect(bytes.uint16LE(at: -1) == nil)
        #expect(bytes.byte(at: 4) == nil)
        #expect(bytes.byte(at: 2) == 0x78)
        #expect(bytes.uint16BE(at: 0) == 0x3412)
    }

    @Test("huge / negative offsets can't overflow into a valid index")
    func overflowSafe() {
        let bytes: [UInt8] = [0x34, 0x12, 0x78, 0x56]
        // offset + width would trap (or wrap) for Int.max, the helpers compare against count - width
        #expect(!bytes.hasBytes(at: .max, width: 2))
        #expect(!bytes.hasBytes(at: .max - 1, width: 4))
        #expect(!bytes.hasBytes(at: 0, width: .max))
        #expect(!bytes.hasBytes(at: .min, width: 1))
        #expect(!bytes.hasBytes(at: 1, width: -1))
        #expect(bytes.hasBytes(at: 0, width: 4))
        #expect(bytes.hasBytes(at: 4, width: 0))
        #expect(bytes.uint16LE(at: .max) == nil)
        #expect(bytes.uint16BE(at: .max) == nil)
        #expect(bytes.uint32LE(at: .max) == nil)
        #expect(bytes.byte(at: .max) == nil)
        #expect(bytes.byte(at: .min) == nil)
        #expect([UInt8]().uint16LE(at: 0) == nil)
        // the parsers lean on the same helpers, so a hostile offset never traps them either
        #expect(HDMIInfoFrameParser.parseTiming([UInt8](repeating: 0xFF, count: 3)) == nil)
    }
}
