import Foundation
import Testing
@testable import PrismHDRCore

// drm / avi / spd / vtem / timing parsing, checked against live 4k x dumps + hand built spec frames

// cta-861.3 static metadata descriptor type 1 for a bt.2020 / 1000 nit hdr10 master
// primaries go g, b, r (the hevc order consoles use) in 0.00002 units, all u16 le
private func hdr10Descriptor() -> [UInt8] {
    var out: [UInt8] = []
    func u16(_ value: Int) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8(value >> 8))
    }
    u16(8500); u16(39850)  // green 0.170, 0.797
    u16(6550); u16(2300)   // blue 0.131, 0.046
    u16(35400); u16(14600) // red 0.708, 0.292
    u16(15635); u16(16450) // d65 0.3127, 0.3290
    u16(1000)              // max mastering, 1 nit units
    u16(50)                // min mastering, 0.0001 nit units -> 0.005
    u16(1000)              // maxcll
    u16(400)               // maxfall
    return out
}

// [87 01 1a cs eotf smd desc...] the spec layout w/ a real checksum
private func drmWithChecksum(eotf: UInt8) -> [UInt8] {
    var bytes: [UInt8] = [0x87, 0x01, 0x1A, 0x00, eotf, 0x00] + hdr10Descriptor()
    bytes[3] = ATPacket.lrc(bytes)
    return bytes + [0, 0]
}

// [87 01 1a eotf smd desc...] the packed layout the 4k x actually ships
private func drmPacked(eotf: UInt8) -> [UInt8] {
    let bytes: [UInt8] = [0x87, 0x01, 0x1A, eotf, 0x00] + hdr10Descriptor()
    return bytes + [UInt8](repeating: 0, count: 32 - bytes.count)
}

@Suite("drm infoframe (hdr static metadata)")
struct DRMInfoFrameTests {
    @Test("live ps5 frame: hdr10 pq, packed layout, no mastering data")
    func livePS5() throws {
        let hdr = try #require(HDMIInfoFrameParser.parseDRM(LiveCapture.drm))
        #expect(hdr.isHDR)
        #expect(hdr.eotf == .pq)
        #expect(hdr.transfer == .pq)
        #expect(hdr.layout == .packedNoChecksum)
        #expect(hdr.descriptorID == 0)
        #expect(!hdr.hasMasteringPrimaries)
        #expect(hdr.primariesName == "unspecified")
        #expect(hdr.maxCLL == 0)
        #expect(hdr.contentPeakNits == nil)
        #expect(hdr.masteringDisplayColorVolumeSEI == nil)
        #expect(hdr.contentLightLevelSEI == nil)
        #expect(hdr.summary == "HDR10 PQ")
    }

    @Test("full hdr10 metadata decodes the same from both layouts", arguments: [true, false])
    func hdr10Metadata(withChecksum: Bool) throws {
        // the layout is picked by the caller, never guessed from the bytes: the 4k x is always packed,
        // spec frames (other cards, analyzers) go thru the standard cta parser
        let hdr = try #require(withChecksum
            ? HDMIInfoFrameParser.parseStandardCTADRM(drmWithChecksum(eotf: 2))
            : HDMIInfoFrameParser.parseDRM(drmPacked(eotf: 2)))

        #expect(hdr.layout == (withChecksum ? .withChecksum : .packedNoChecksum))
        #expect(hdr.transfer == .pq)
        #expect(hdr.hasMasteringPrimaries)
        #expect(hdr.primariesName == "BT.2020")
        // g,b,r on the wire still lands in the right slots
        #expect(isClose(hdr.red.x, 0.708) && isClose(hdr.red.y, 0.292))
        #expect(isClose(hdr.green.x, 0.170) && isClose(hdr.green.y, 0.797))
        #expect(isClose(hdr.blue.x, 0.131) && isClose(hdr.blue.y, 0.046))
        #expect(isClose(hdr.whitePoint.x, 0.3127) && isClose(hdr.whitePoint.y, 0.3290))
        #expect(hdr.maxMasteringLuminance == 1000)
        #expect(isClose(hdr.minMasteringLuminance, 0.005))
        #expect(hdr.maxCLL == 1000)
        #expect(hdr.maxFALL == 400)
        #expect(hdr.contentPeakNits == 1000)
        #expect(hdr.summary.contains("MaxCLL 1000"))
    }

    @Test("packed frame whose bytes happen to sum to 0 still decodes as packed pq")
    func checksumCollision() throws {
        // the live ps5 frame w/ maxcll 92: 87 + 01 + 1a + 02 + 5c == 0x100, so a "does it checksum?" guess
        // would read byte 3 (the eotf) as a checksum and call it sdr
        var bytes = LiveCapture.drm
        bytes[25] = 92
        #expect(InfoFrameLayoutDetector.hasValidChecksum(bytes, type: HDMIInfoFrameParser.drmType, minimumLength: 2))
        let hdr = try #require(HDMIInfoFrameParser.parseDRM(bytes))
        #expect(hdr.layout == .packedNoChecksum)
        #expect(hdr.eotf == .pq)
        #expect(hdr.transfer == .pq)
        #expect(hdr.maxCLL == 92)
        #expect(hdr.contentPeakNits == 92)
    }

    @Test("packed parser never reads past the declared payload length")
    func declaredLengthBound() throws {
        // declared 2 bytes (eotf + smd id only): the trailing struct bytes must not become mastering data
        var bytes = drmPacked(eotf: 2)
        bytes[2] = 2
        let hdr = try #require(HDMIInfoFrameParser.parseDRM(bytes))
        #expect(hdr.transfer == .pq)
        #expect(!hdr.hasMasteringPrimaries)
        #expect(hdr.maxCLL == 0)
    }

    @Test("bad version / length / truncation is rejected, not decoded")
    func malformed() {
        var wrongVersion = drmPacked(eotf: 2)
        wrongVersion[1] = 0x02
        #expect(HDMIInfoFrameParser.parseDRM(wrongVersion) == nil)

        var tooLong = drmPacked(eotf: 2)
        tooLong[2] = 27
        #expect(HDMIInfoFrameParser.parseDRM(tooLong) == nil)

        #expect(HDMIInfoFrameParser.parseDRM(Array(drmPacked(eotf: 2).prefix(20))) == nil)

        // the standard parser insists on a real checksum
        var broken = drmWithChecksum(eotf: 2)
        broken[3] ^= 0x01
        #expect(HDMIInfoFrameParser.parseStandardCTADRM(broken) == nil)
    }

    @Test("hevc sei blobs for CAEDRMetadata are big endian g,b,r")
    func seiPayloads() throws {
        let hdr = try #require(HDMIInfoFrameParser.parseDRM(drmPacked(eotf: 2)))
        let mdcv = try #require(hdr.masteringDisplayColorVolumeSEI)
        #expect(mdcv.count == 24)
        #expect(Array(mdcv.prefix(4)) == [0x21, 0x34, 0x9B, 0xAA]) // green 8500, 39850
        #expect(Array(mdcv[8..<12]) == [0x8A, 0x48, 0x39, 0x08])   // red 35400, 14600
        #expect(Array(mdcv[16..<20]) == [0x00, 0x98, 0x96, 0x80])  // 1000 nits in 0.0001 units
        #expect(Array(mdcv[20..<24]) == [0x00, 0x00, 0x00, 0x32])  // 0.005 nits
        #expect(hdr.contentLightLevelSEI == Data([0x03, 0xE8, 0x01, 0x90]))
    }

    @Test("max mastering is the fallback peak when maxcll is missing")
    func peakFallback() {
        let hdr = HDMIHDRMetadata(eotf: .pq, rawEOTF: 2, maxMasteringLuminance: 4000)
        #expect(hdr.contentPeakNits == 4000)
    }

    @Test("hlg + traditional gamma eotfs")
    func otherEOTFs() throws {
        let hlg = try #require(HDMIInfoFrameParser.parseDRM(drmPacked(eotf: 3)))
        #expect(hlg.transfer == .hlg)
        #expect(hlg.isHDR)

        let traditional = try #require(HDMIInfoFrameParser.parseDRM(drmPacked(eotf: 1)))
        #expect(traditional.eotf == .traditionalHDR)
    }

    @Test("sdr: a drm frame w/ eotf 0 parses but isn't hdr")
    func sdrEOTF() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = 0x87
        bytes[1] = 0x01
        bytes[2] = 0x1A
        let sdr = try #require(HDMIInfoFrameParser.parseDRM(bytes))
        #expect(!sdr.isHDR)
        #expect(sdr.transfer == .sdr)
    }

    @Test("sdr: no drm infoframe at all (the card zero fills) is nil")
    func noInfoFrame() {
        #expect(HDMIInfoFrameParser.parseDRM([UInt8](repeating: 0, count: 32)) == nil)
        #expect(HDMIInfoFrameParser.parseDRM([]) == nil)
        #expect(HDMIInfoFrameParser.parseDRM([0x87, 0x01]) == nil)
        #expect(HDMISignalState(timing: HDMIInfoFrameParser.parseTiming(LiveCapture.timing)).inputTransfer == .sdr)
    }

    @Test("other infoframes + garbage are rejected")
    func wrongType() {
        #expect(HDMIInfoFrameParser.parseDRM(LiveCapture.avi) == nil)
        #expect(HDMIInfoFrameParser.parseDRM(LiveCapture.spd) == nil)
        #expect(HDMIInfoFrameParser.parseDRM(LiveCapture.timing) == nil)
    }

    @Test("bit 7 of the type byte is optional")
    func typeWithoutBit7() throws {
        var bytes = drmPacked(eotf: 2)
        bytes[0] = 0x07
        let hdr = try #require(HDMIInfoFrameParser.parseDRM(bytes))
        #expect(hdr.transfer == .pq)
        #expect(hdr.maxCLL == 1000)
    }
}

@Suite("avi infoframe")
struct AVIInfoFrameTests {
    @Test("live ps5 frame: rgb, bt.2020, full range, vic 97")
    func livePS5() throws {
        let avi = try #require(HDMIInfoFrameParser.parseAVI(LiveCapture.avi))
        #expect(avi.layout == .withChecksum)
        #expect(avi.version == 2)
        #expect(avi.colorFormat == .rgb)
        #expect(!avi.colorFormat.isYCbCr)
        #expect(avi.colorimetry == .bt2020)
        #expect(avi.colorimetry.isBT2020)
        #expect(avi.rgbQuantization == .full)
        #expect(avi.isFullRange)
        #expect(avi.vic == 97)
        #expect(avi.vicLabel == "2160p60")
        #expect(!avi.itContent)
        #expect(avi.summary == "RGB • BT.2020 • full • VIC 97 2160p60")
    }

    @Test("ycbcr 4:2:2 limited bt.709 1080p60")
    func ycbcr422() throws {
        var bytes: [UInt8] = [0x82, 0x02, 0x0D, 0x00, 0x20, 0x80, 0x00, 16, 0x00] + [UInt8](repeating: 0, count: 8)
        bytes[3] = ATPacket.lrc(bytes)
        let avi = try #require(HDMIInfoFrameParser.parseAVI(bytes))
        #expect(avi.layout == .withChecksum)
        #expect(avi.colorFormat == .ycbcr422)
        #expect(avi.colorFormat.isYCbCr)
        #expect(avi.colorimetry == .bt709)
        #expect(!avi.isFullRange)
        #expect(avi.vic == 16)
    }

    @Test("ycc full range comes from the yq bits, not the rgb q bits")
    func yccQuantization() throws {
        var bytes: [UInt8] = [0x82, 0x02, 0x0D, 0x00, 0x40, 0xC0, 0x60, 97, 0x40] + [UInt8](repeating: 0, count: 8)
        bytes[3] = ATPacket.lrc(bytes)
        let avi = try #require(HDMIInfoFrameParser.parseAVI(bytes))
        #expect(avi.colorFormat == .ycbcr444)
        #expect(avi.colorimetry == .bt2020)
        #expect(avi.yccQuantizationFull)
        #expect(avi.isFullRange)
    }

    @Test("avi v4 reads the y2 bit")
    func version4ColorFormat() throws {
        var bytes: [UInt8] = [0x82, 0x04, 0x0E, 0x00, 0xE0, 0x00, 0x00, 0x00, 0x00] + [UInt8](repeating: 0, count: 9)
        bytes[3] = ATPacket.lrc(bytes)
        let avi = try #require(HDMIInfoFrameParser.parseAVI(bytes))
        #expect(avi.version == 4)
        #expect(avi.colorFormat == .idoDefined)
    }

    @Test("default rgb quantization follows cta: ce vic -> limited, it timing -> full")
    func defaultQuantization() throws {
        var ce: [UInt8] = [0x82, 0x02, 0x0D, 0x00, 0x00, 0x80, 0x00, 16, 0x00] + [UInt8](repeating: 0, count: 8)
        ce[3] = ATPacket.lrc(ce)
        let ceFrame = try #require(HDMIInfoFrameParser.parseAVI(ce))
        #expect(!ceFrame.isFullRange)

        var it: [UInt8] = [0x82, 0x02, 0x0D, 0x00, 0x00, 0x80, 0x80, 0, 0x00] + [UInt8](repeating: 0, count: 8)
        it[3] = ATPacket.lrc(it)
        let itFrame = try #require(HDMIInfoFrameParser.parseAVI(it))
        #expect(itFrame.isFullRange)
        #expect(itFrame.itContent)
    }

    @Test("vic 1 (640x480, the one it format vic) defaults to full range")
    func vic1FullRange() throws {
        var bytes: [UInt8] = [0x82, 0x02, 0x0D, 0x00, 0x00, 0x80, 0x00, 1, 0x00] + [UInt8](repeating: 0, count: 8)
        bytes[3] = ATPacket.lrc(bytes)
        let avi = try #require(HDMIInfoFrameParser.parseAVI(bytes))
        #expect(avi.rgbQuantization == .default)
        #expect(avi.vic == 1)
        #expect(avi.isFullRange)

        var vic2 = bytes
        vic2[7] = 2
        vic2[3] = 0
        vic2[3] = ATPacket.lrc(vic2)
        #expect(HDMIInfoFrameParser.parseAVI(vic2)?.isFullRange == false)
    }

    @Test("bad checksum still decodes, just gets flagged")
    func checksumMismatch() throws {
        var bytes = LiveCapture.avi
        bytes[3] ^= 0xFF
        let avi = try #require(HDMIInfoFrameParser.parseAVI(bytes))
        #expect(avi.layout == .checksumMismatch)
        #expect(avi.vic == 97)
        #expect(avi.colorimetry == .bt2020)
    }

    @Test("headerless payload decodes from pb1 at 0")
    func headerless() throws {
        let avi = try #require(HDMIInfoFrameParser.parseAVI([0x00, 0xE8, 0x68, 0x61, 0x40]))
        #expect(avi.layout == .headerless)
        #expect(avi.colorimetry == .bt2020)
        #expect(avi.vic == 97)
    }

    @Test("empty / zero filled avi is nil")
    func empty() {
        #expect(HDMIInfoFrameParser.parseAVI([UInt8](repeating: 0, count: 20)) == nil)
        #expect(HDMIInfoFrameParser.parseAVI([0x82, 0x02]) == nil)
    }
}

@Suite("spd infoframe")
struct SPDInfoFrameTests {
    @Test("live ps5 frame: packed, vendor SCEI, product PS5, type game")
    func livePS5() throws {
        let spd = try #require(HDMIInfoFrameParser.parseSPD(LiveCapture.spd))
        #expect(spd.layout == .packedNoChecksum)
        #expect(spd.vendor == "SCEI")
        #expect(spd.product == "PS5")
        #expect(spd.sourceType == 0x08)
        #expect(spd.sourceTypeLabel == "game")
        #expect(spd.displayName == "PS5")
    }

    @Test("spec layout w/ checksum")
    func withChecksum() throws {
        var bytes = [UInt8](repeating: 0, count: 29)
        bytes[0] = 0x83
        bytes[1] = 0x01
        bytes[2] = 0x19
        for (i, c) in "Nintendo".utf8.enumerated() { bytes[4 + i] = c }
        for (i, c) in "Switch 2".utf8.enumerated() { bytes[12 + i] = c }
        bytes[28] = 0x08
        bytes[3] = ATPacket.lrc(bytes)
        let spd = try #require(HDMIInfoFrameParser.parseStandardCTASPD(bytes))
        #expect(spd.layout == .withChecksum)
        #expect(spd.vendor == "Nintendo")
        #expect(spd.product == "Switch 2")
        #expect(spd.sourceTypeLabel == "game")
    }

    @Test("vendor is the fallback name, non printable bytes get scrubbed")
    func vendorFallback() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = 0x83
        bytes[1] = 0x01
        bytes[2] = 0x19
        bytes[3] = 0x41 // 'A'
        bytes[4] = 0x07 // bell char, should turn into whitespace + get trimmed
        let spd = try #require(HDMIInfoFrameParser.parseSPD(bytes))
        #expect(spd.vendor == "A")
        #expect(spd.product.isEmpty)
        #expect(spd.displayName == "A")
    }

    @Test("zero filled spd is nil")
    func empty() {
        #expect(HDMIInfoFrameParser.parseSPD([UInt8](repeating: 0, count: 32)) == nil)
        #expect(HDMIInfoFrameParser.parseSPD([0x83]) == nil)
    }
}

// pb0 flags, pb1 rsvd, pb2 org, pb3-4 tag (be), pb5-6 length (be), pb7.. md0-md3
private func vtemDataSet(md: [UInt8], withEMPHeader: Bool, count: Int = 16) -> [UInt8] {
    var bytes: [UInt8] = withEMPHeader ? [0x7F, 0x00, 0x00] : []
    bytes += [0x00, 0x00, 0x01, 0x00, 0x01, 0x00, UInt8(md.count)] + md
    return bytes + [UInt8](repeating: 0, count: max(count - bytes.count, 0))
}

@Suite("vtem (hdmi 2.1 vrr)")
struct VTEMTests {
    @Test("emp header layout: md0 sits at pb0 + 7")
    func empHeader() throws {
        let bytes = vtemDataSet(md: [0x01, 0x00, 0x00, 60], withEMPHeader: true, count: 32)
        #expect(HDMIInfoFrameParser.classifyVTEM(bytes) == .valid(pb0: 3))
        let vtem = try #require(HDMIInfoFrameParser.parseVTEM(bytes))
        #expect(vtem.vrrEnabled)
        #expect(!vtem.qmsEnabled)
        #expect(vtem.baseRefreshRate == 60)
        #expect(vtem.summary == "VRR on • base 60 Hz")
    }

    @Test("qms, m_const, rb + the 10 bit base refresh rate")
    func qmsBits() throws {
        // fva m1 = 3, qms, m_const, vrr off / base vfront 5 / rb + top bit of the base rate / 0x120 = 288 hz
        let bytes = vtemDataSet(md: [0x36, 0x05, 0x05, 0x20], withEMPHeader: false)
        #expect(HDMIInfoFrameParser.classifyVTEM(bytes) == .valid(pb0: 0))
        let vtem = try #require(HDMIInfoFrameParser.parseVTEM(bytes))
        #expect(!vtem.vrrEnabled)
        #expect(vtem.mConst)
        #expect(vtem.qmsEnabled)
        #expect(vtem.fvaFactorM1 == 3)
        #expect(vtem.baseVFront == 5)
        #expect(vtem.reducedBlanking)
        #expect(vtem.baseRefreshRate == 288)
        #expect(vtem.summary == "QMS • base 288 Hz")
    }

    @Test("vrr off: the card's real 12 byte 'no vtem' reply is empty, not vrr")
    func vrrOff() throws {
        // captured live from the 4k x w/ vrr off on the ps5
        let live: [UInt8] = [UInt8](repeating: 0, count: 11) + [0x50]
        #expect(HDMIInfoFrameParser.classifyVTEM(live) == .empty)
        #expect(HDMIInfoFrameParser.parseVTEM(live) == nil)
        #expect(ATCommandID.getVTEM.acceptsPayload(live))

        #expect(HDMIInfoFrameParser.classifyVTEM([UInt8](repeating: 0, count: 32)) == .empty)
        #expect(HDMIInfoFrameParser.parseVTEM([UInt8](repeating: 0, count: 32)) == nil)

        var header = [UInt8](repeating: 0, count: 16)
        header[0] = 0x7F
        #expect(HDMIInfoFrameParser.classifyVTEM(header) == .empty)

        // a real data set that just says "off"
        let off = try #require(HDMIInfoFrameParser.parseVTEM(vtemDataSet(md: [0, 0, 0, 0], withEMPHeader: false)))
        #expect(off.summary == "VRR off")
    }

    @Test("a 40 byte timing reply that landed in the vtem mailbox is rejected")
    func timingIsNotVTEM() {
        // the old parser read this as vrr on at 850 hz
        #expect(HDMIInfoFrameParser.classifyVTEM(LiveCapture.timing) == .invalid)
        #expect(HDMIInfoFrameParser.parseVTEM(LiveCapture.timing) == nil)
        #expect(!ATCommandID.getVTEM.acceptsPayload(LiveCapture.timing))
        // even cut down to a vtem sized blob it has no org / tag / length
        let prefix = Array(LiveCapture.timing.prefix(16))
        #expect(HDMIInfoFrameParser.classifyVTEM(prefix) == .invalid)
        #expect(!ATCommandID.getVTEM.acceptsPayload(prefix))
    }

    @Test("wrong org / tag / short data set / infoframes are invalid")
    func strictHeader() {
        var wrongOrg = vtemDataSet(md: [1, 0, 0, 60], withEMPHeader: false)
        wrongOrg[2] = 0x02
        #expect(HDMIInfoFrameParser.classifyVTEM(wrongOrg) == .invalid)

        var wrongTag = vtemDataSet(md: [1, 0, 0, 60], withEMPHeader: false)
        wrongTag[4] = 0x02
        #expect(HDMIInfoFrameParser.classifyVTEM(wrongTag) == .invalid)

        var shortSet = vtemDataSet(md: [1, 0, 0, 60], withEMPHeader: false)
        shortSet[6] = 0x03
        #expect(HDMIInfoFrameParser.classifyVTEM(shortSet) == .invalid)

        #expect(HDMIInfoFrameParser.classifyVTEM(LiveCapture.drm) == .invalid)
        #expect(HDMIInfoFrameParser.classifyVTEM(LiveCapture.avi) == .invalid)
        #expect(HDMIInfoFrameParser.classifyVTEM([0, 0, 0]) == .invalid)
    }
}

@Suite("hdmi timing")
struct TimingTests {
    @Test("live ps5 2160p60 timing")
    func livePS5() throws {
        let timing = try #require(HDMIInfoFrameParser.parseTiming(LiveCapture.timing))
        #expect(timing.hActive == 3840)
        #expect(timing.vActive == 2160)
        #expect(isClose(timing.refreshHz, 59.93))
        #expect(timing.hTotal == 4400)
        #expect(timing.vTotal == 2250)
        let pixelClock = try #require(timing.pixelClockMHz)
        #expect(isClose(pixelClock, 593.3070, tolerance: 1e-3))
        #expect(timing.resolutionLabel == "4K")
        #expect(timing.shortLabel == "4K 59.9Hz")
        #expect(timing.description == "3840×2160 @ 59.93 Hz")
    }

    @Test("1440p144 w/o totals has no pixel clock")
    func noTotals() throws {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[6] = 0xA0; bytes[7] = 0x05   // 1440
        bytes[8] = 0x00; bytes[9] = 0x0A   // 2560
        bytes[14] = 0x40; bytes[15] = 0x38 // 14400 centi hz
        let timing = try #require(HDMIInfoFrameParser.parseTiming(bytes))
        #expect(timing.shortLabel == "1440p 144Hz")
        #expect(timing.pixelClockMHz == nil)
    }

    @Test("too short or zero sized timing is nil")
    func invalid() {
        #expect(HDMIInfoFrameParser.parseTiming([0x30, 0x00, 0xCA]) == nil)
        #expect(HDMIInfoFrameParser.parseTiming([UInt8](repeating: 0, count: 40)) == nil)
    }

    @Test("refresh labels", arguments: [(60.0, "60"), (59.94, "59.9"), (59.93, "59.9"), (143.99, "144"), (120.0, "120"), (50.0, "50")])
    func refreshLabels(hz: Double, label: String) {
        #expect(HDMITimingInfo.formatRefresh(hz) == label)
    }

    @Test("resolution labels")
    func resolutionLabels() {
        #expect(HDMITimingInfo.resolutionLabel(width: 3840, height: 2160) == "4K")
        #expect(HDMITimingInfo.resolutionLabel(width: 2560, height: 1440) == "1440p")
        #expect(HDMITimingInfo.resolutionLabel(width: 3440, height: 1440) == "UW 1440p")
        #expect(HDMITimingInfo.resolutionLabel(width: 1234, height: 567) == "1234×567")
    }
}

@Suite("signal state + misc replies")
struct SignalStateTests {
    @Test("telemetry label for the live ps5 signal")
    func liveTelemetry() {
        var state = HDMISignalState(cableConnected: true,
                                    videoStable: true,
                                    timing: HDMIInfoFrameParser.parseTiming(LiveCapture.timing),
                                    hdr: HDMIInfoFrameParser.parseDRM(LiveCapture.drm),
                                    avi: HDMIInfoFrameParser.parseAVI(LiveCapture.avi))
        #expect(state.hasSignal)
        #expect(state.inputTransfer == .pq)
        #expect(state.telemetryLabel == "4K 59.9Hz • HDR10")

        state.spd = HDMIInfoFrameParser.parseSPD(LiveCapture.spd)
        #expect(state.telemetryLabel == "PS5 • 4K 59.9Hz • HDR10")

        state.vtem = HDMIInfoFrameParser.parseVTEM(vtemDataSet(md: [0x01, 0, 0, 0], withEMPHeader: false))
        #expect(state.isVRRActive)
        #expect(state.telemetryLabel.hasSuffix("• VRR"))
    }

    @Test("sdr + no signal labels")
    func sdrAndNoSignal() {
        let sdr = HDMISignalState(cableConnected: true, videoStable: true, timing: HDMIInfoFrameParser.parseTiming(LiveCapture.timing))
        #expect(sdr.telemetryLabel == "4K 59.9Hz • SDR")

        let unplugged = HDMISignalState(cableConnected: false)
        #expect(!unplugged.hasSignal)
        #expect(unplugged.telemetryLabel.isEmpty)
        #expect(!HDMISignalState.unknown.hasSignal)
    }

    @Test("u32 flag replies")
    func flags() {
        #expect(HDMIInfoFrameParser.parseFlag([1, 0, 0, 0]) == true)
        #expect(HDMIInfoFrameParser.parseFlag([0, 0, 0, 0]) == false)
        #expect(HDMIInfoFrameParser.parseFlag([1]) == true)
        #expect(HDMIInfoFrameParser.parseFlag([]) == nil)
    }

    @Test("firmware string")
    func systemInfo() {
        #expect(HDMIInfoFrameParser.parseSystemInfo(LiveCapture.firmware) == "DB2059#1097")
        #expect(HDMIInfoFrameParser.parseSystemInfo([0, 0, 0]) == nil)
    }

    @Test("hex dump rows")
    func hexDump() {
        #expect(HDMIInfoFrameParser.hexDump([]) == "(empty)")
        #expect(HDMIInfoFrameParser.hexDump([0x87, 0x01]) == "0000  87 01")
        let rows = HDMIInfoFrameParser.hexDump(LiveCapture.timing).split(separator: "\n")
        #expect(rows.count == 3)
        #expect(rows[2] == "0020  78 25 5D 23 07 21 FB 04")
    }
}
