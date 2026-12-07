import Foundation

// cta-861 infoframe parsing for whatever the 4k x hands back over the at protocol
//
// the card isn't consistent about layouts, but it *is* deterministic per command (verified live on a
// 4k x rev.2): drm (0x65) + spd (0x4b) come back as the packed AT_*_INFO_T structs [type ver len pb1 ...]
// w/o a checksum byte (that's literally what elgato's IsVideoHDR reads), while avi (0x92) keeps the
// standard [type ver len checksum pb1 ...] shape. so each live parser decodes its one known layout -
// never "whichever layout the checksum happens to agree with", since a packed frame passes a checksum
// test by pure luck 1 in 256 times (maxcll 92 on a ps5 did exactly that and decoded hdr10 as sdr).
// spec frames from anything else go thru the explicit parseStandardCTA* parsers. raw bytes stick around
// so the diagnostics panel can show exactly what came over the wire

// MARK: - shared bits

public enum HDMIEOTF: UInt8, Sendable, Codable, CaseIterable {
    case sdr = 0
    case traditionalHDR = 1
    case pq = 2
    case hlg = 3

    public var label: String {
        switch self {
        case .sdr: "SDR"
        case .traditionalHDR: "HDR (gamma)"
        case .pq: "HDR10 PQ"
        case .hlg: "HLG"
        }
    }

    public var isHDR: Bool { self != .sdr }
}

public struct Chromaticity: Sendable, Equatable, Codable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = Chromaticity(x: 0, y: 0)

    func isClose(to other: Chromaticity, tolerance: Double = 0.004) -> Bool {
        abs(x - other.x) <= tolerance && abs(y - other.y) <= tolerance
    }
}

public enum InfoFrameLayout: String, Sendable, Equatable {
    case withChecksum = "header + checksum"
    case checksumMismatch = "header + bad checksum"
    case packedNoChecksum = "header, no checksum"
    case headerless = "payload only"
}

enum InfoFrameLayoutDetector {
    // standard cta-861 framing: [type ver len checksum pb1 ...] where the whole frame sums to zero
    static func hasValidChecksum(_ bytes: [UInt8], type: UInt8, minimumLength: Int) -> Bool {
        guard let first = bytes.first, first & 0x7F == type & 0x7F, bytes.count >= 4 else { return false }
        let declaredLength = Int(bytes[2])
        let total = 4 + declaredLength
        return declaredLength >= minimumLength && bytes.count >= total && ATPacket.checksum8(bytes[0..<total]) == 0
    }
}

// MARK: - drm infoframe (hdr static metadata)

public struct HDMIHDRMetadata: Sendable, Equatable {
    public var eotf: HDMIEOTF?
    public var rawEOTF: UInt8
    public var descriptorID: UInt8
    public var red: Chromaticity
    public var green: Chromaticity
    public var blue: Chromaticity
    public var whitePoint: Chromaticity
    public var maxMasteringLuminance: Double  // nits
    public var minMasteringLuminance: Double  // nits
    public var maxCLL: Double                 // nits
    public var maxFALL: Double                // nits
    public var layout: InfoFrameLayout
    public var raw: [UInt8]

    public init(eotf: HDMIEOTF?, rawEOTF: UInt8, descriptorID: UInt8 = 0,
                red: Chromaticity = .zero, green: Chromaticity = .zero, blue: Chromaticity = .zero,
                whitePoint: Chromaticity = .zero,
                maxMasteringLuminance: Double = 0, minMasteringLuminance: Double = 0,
                maxCLL: Double = 0, maxFALL: Double = 0,
                layout: InfoFrameLayout = .packedNoChecksum, raw: [UInt8] = []) {
        self.eotf = eotf
        self.rawEOTF = rawEOTF
        self.descriptorID = descriptorID
        self.red = red
        self.green = green
        self.blue = blue
        self.whitePoint = whitePoint
        self.maxMasteringLuminance = maxMasteringLuminance
        self.minMasteringLuminance = minMasteringLuminance
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
        self.layout = layout
        self.raw = raw
    }

    // mirrors elgato's IsVideoHDR: drm type + any non-zero eotf
    public var isHDR: Bool { rawEOTF != 0 }

    public var transfer: HDMIEOTF { eotf ?? (isHDR ? .pq : .sdr) }

    public var hasMasteringPrimaries: Bool {
        red != .zero && green != .zero && blue != .zero && whitePoint != .zero
    }

    public var primariesName: String {
        guard hasMasteringPrimaries else { return "unspecified" }
        if red.isClose(to: .init(x: 0.708, y: 0.292)) && green.isClose(to: .init(x: 0.170, y: 0.797)) && blue.isClose(to: .init(x: 0.131, y: 0.046)) {
            return "BT.2020"
        }
        if red.isClose(to: .init(x: 0.680, y: 0.320)) && green.isClose(to: .init(x: 0.265, y: 0.690)) && blue.isClose(to: .init(x: 0.150, y: 0.060)) {
            return "Display P3"
        }
        if red.isClose(to: .init(x: 0.640, y: 0.330)) && green.isClose(to: .init(x: 0.300, y: 0.600)) && blue.isClose(to: .init(x: 0.150, y: 0.060)) {
            return "BT.709"
        }
        return "custom"
    }

    // best guess at the brightest thing the source will actually send, used as the bt.2390 source peak
    public var contentPeakNits: Double? {
        if maxCLL > 0 { return maxCLL }
        if maxMasteringLuminance > 0 { return maxMasteringLuminance }
        return nil
    }

    // hevc sei mastering display colour volume (d.2.28): 24 bytes big endian, primaries in g, b, r order
    // this is exactly what CAEDRMetadata.hdr10(displayInfo:...) wants
    public var masteringDisplayColorVolumeSEI: Data? {
        guard hasMasteringPrimaries, maxMasteringLuminance > 0 else { return nil }
        var data = Data()
        func appendU16(_ value: Double, unit: Double) {
            let raw = UInt16(clamping: Int((value / unit).rounded()))
            data.append(UInt8(raw >> 8))
            data.append(UInt8(raw & 0xFF))
        }
        func appendU32(_ value: Double, unit: Double) {
            let raw = UInt32(clamping: Int((value / unit).rounded()))
            data.append(UInt8(raw >> 24))
            data.append(UInt8((raw >> 16) & 0xFF))
            data.append(UInt8((raw >> 8) & 0xFF))
            data.append(UInt8(raw & 0xFF))
        }
        for primary in [green, blue, red] {
            appendU16(primary.x, unit: 0.00002)
            appendU16(primary.y, unit: 0.00002)
        }
        appendU16(whitePoint.x, unit: 0.00002)
        appendU16(whitePoint.y, unit: 0.00002)
        appendU32(maxMasteringLuminance, unit: 0.0001)
        appendU32(minMasteringLuminance, unit: 0.0001)
        return data
    }

    // hevc sei content light level info (d.2.35): maxcll + maxfall, u16 big endian
    public var contentLightLevelSEI: Data? {
        guard maxCLL > 0 || maxFALL > 0 else { return nil }
        let cll = UInt16(clamping: Int(maxCLL.rounded()))
        let fall = UInt16(clamping: Int(maxFALL.rounded()))
        return Data([UInt8(cll >> 8), UInt8(cll & 0xFF), UInt8(fall >> 8), UInt8(fall & 0xFF)])
    }

    public var summary: String {
        var parts = [transfer.label]
        if maxMasteringLuminance > 0 {
            parts.append(String(format: "master %.0f/%.4g nits", maxMasteringLuminance, minMasteringLuminance))
        }
        if maxCLL > 0 { parts.append(String(format: "MaxCLL %.0f", maxCLL)) }
        if maxFALL > 0 { parts.append(String(format: "MaxFALL %.0f", maxFALL)) }
        return parts.joined(separator: " • ")
    }
}

// MARK: - avi infoframe

public struct AVIInfoFrame: Sendable, Equatable {
    public enum ColorFormat: UInt8, Sendable {
        case rgb = 0, ycbcr422 = 1, ycbcr444 = 2, ycbcr420 = 3, reserved4 = 4, reserved5 = 5, reserved6 = 6, idoDefined = 7

        public var label: String {
            switch self {
            case .rgb: "RGB"
            case .ycbcr422: "YCbCr 4:2:2"
            case .ycbcr444: "YCbCr 4:4:4"
            case .ycbcr420: "YCbCr 4:2:0"
            case .idoDefined: "IDO defined"
            default: "reserved"
            }
        }

        public var isYCbCr: Bool { self == .ycbcr422 || self == .ycbcr444 || self == .ycbcr420 }
    }

    public enum Colorimetry: Sendable, Equatable {
        case noData, bt601, bt709, xvYCC601, xvYCC709, sYCC601, opYCC601, opRGB
        case bt2020ConstantLuminance, bt2020, additional(UInt8)

        public var label: String {
            switch self {
            case .noData: "no data"
            case .bt601: "BT.601"
            case .bt709: "BT.709"
            case .xvYCC601: "xvYCC 601"
            case .xvYCC709: "xvYCC 709"
            case .sYCC601: "sYCC 601"
            case .opYCC601: "opYCC 601"
            case .opRGB: "opRGB"
            case .bt2020ConstantLuminance: "BT.2020 cl"
            case .bt2020: "BT.2020"
            case .additional(let ace): "ext (ACE \(ace))"
            }
        }

        public var isBT2020: Bool { self == .bt2020 || self == .bt2020ConstantLuminance }
    }

    public enum Quantization: UInt8, Sendable {
        case `default` = 0, limited = 1, full = 2, reserved = 3

        public var label: String {
            switch self {
            case .default: "default"
            case .limited: "limited"
            case .full: "full"
            case .reserved: "reserved"
            }
        }
    }

    public var version: UInt8
    public var colorFormat: ColorFormat
    public var colorimetry: Colorimetry
    public var rgbQuantization: Quantization
    public var yccQuantizationFull: Bool
    public var vic: UInt8
    public var itContent: Bool
    public var pixelRepetition: UInt8
    public var layout: InfoFrameLayout
    public var raw: [UInt8]

    // what range the hdmi link itself is carrying (the uvc output range is a separate question)
    public var isFullRange: Bool {
        if colorFormat.isYCbCr { return yccQuantizationFull }
        switch rgbQuantization {
        case .full: return true
        case .limited: return false
        default:
            // cta-861 default: ce video formats are limited, it formats are full - and vic 1 (640x480p60) is
            // the one vic that's an it format, so it defaults to full too
            return vic == 0 || vic == 1
        }
    }

    public var vicLabel: String { AVIInfoFrame.vicDescription(vic) }

    public var summary: String {
        "\(colorFormat.label) • \(colorimetry.label) • \(isFullRange ? "full" : "limited") • VIC \(vic) \(vicLabel)"
    }

    // just the vics a console / pc realistically sends
    public static func vicDescription(_ vic: UInt8) -> String {
        switch vic {
        case 0: "(no vic / it timing)"
        case 1: "640x480p60"
        case 2, 3: "480p60"
        case 4: "720p60"
        case 5: "1080i60"
        case 16: "1080p60"
        case 17, 18: "576p50"
        case 19: "720p50"
        case 31: "1080p50"
        case 32: "1080p24"
        case 33: "1080p25"
        case 34: "1080p30"
        case 63: "1080p120"
        case 64: "1080p100"
        case 93: "2160p24"
        case 94: "2160p25"
        case 95: "2160p30"
        case 96: "2160p50"
        case 97: "2160p60"
        case 117: "2160p100"
        case 118: "2160p120"
        default: ""
        }
    }
}

// MARK: - spd infoframe

public struct SPDInfoFrame: Sendable, Equatable {
    public var vendor: String
    public var product: String
    public var sourceType: UInt8
    public var layout: InfoFrameLayout
    public var raw: [UInt8]

    public var sourceTypeLabel: String {
        switch sourceType {
        case 0x00: "unknown"
        case 0x01: "digital stb"
        case 0x02: "dvd"
        case 0x03: "d-vhs"
        case 0x04: "hdd recorder"
        case 0x05: "dvc"
        case 0x06: "dsc"
        case 0x07: "video cd"
        case 0x08: "game"
        case 0x09: "pc"
        case 0x0A: "blu-ray"
        case 0x0B: "sacd"
        case 0x0C: "hd dvd"
        case 0x0D: "pmp"
        default: String(format: "0x%02X", sourceType)
        }
    }

    // "PS5" reads way nicer than "SIE PS5" in the status bar
    public var displayName: String? {
        if !product.isEmpty { return product }
        if !vendor.isEmpty { return vendor }
        return nil
    }
}

// MARK: - vtem (hdmi 2.1 vrr)

public struct VTEMInfo: Sendable, Equatable {
    public var vrrEnabled: Bool
    public var mConst: Bool
    public var qmsEnabled: Bool
    public var fvaFactorM1: UInt8
    public var baseVFront: UInt8
    public var baseRefreshRate: Int
    public var reducedBlanking: Bool
    public var raw: [UInt8]

    public var summary: String {
        guard vrrEnabled || qmsEnabled else { return "VRR off" }
        var parts: [String] = []
        if vrrEnabled { parts.append("VRR on") }
        if qmsEnabled { parts.append("QMS") }
        if baseRefreshRate > 0 { parts.append("base \(baseRefreshRate) Hz") }
        return parts.joined(separator: " • ")
    }
}

// MARK: - timing

public struct HDMITimingInfo: Sendable, Equatable {
    public var hActive: Int
    public var vActive: Int
    public var refreshHz: Double
    // totals sit at payload offsets 4 / 2 (verified live: 4400 x 2250 for vic 97 2160p60), 0 if missing
    public var hTotal: Int
    public var vTotal: Int
    public var raw: [UInt8]

    public init(hActive: Int, vActive: Int, refreshHz: Double, hTotal: Int = 0, vTotal: Int = 0, raw: [UInt8] = []) {
        self.hActive = hActive
        self.vActive = vActive
        self.refreshHz = refreshHz
        self.hTotal = hTotal
        self.vTotal = vTotal
        self.raw = raw
    }

    // derived, so it's only shown when the totals look sane
    public var pixelClockMHz: Double? {
        guard hTotal >= hActive, vTotal >= vActive, hTotal > 0, vTotal > 0, refreshHz > 0 else { return nil }
        return Double(hTotal) * Double(vTotal) * refreshHz / 1_000_000
    }

    public var resolutionLabel: String {
        HDMITimingInfo.resolutionLabel(width: hActive, height: vActive)
    }

    public var shortLabel: String {
        "\(resolutionLabel) \(HDMITimingInfo.formatRefresh(refreshHz))Hz"
    }

    public var description: String {
        String(format: "%d×%d @ %.2f Hz", hActive, vActive, refreshHz)
    }

    public static func resolutionLabel(width: Int, height: Int) -> String {
        switch (width, height) {
        case (7680, 4320): "8K"
        case (4096, 2160): "DCI 4K"
        case (3840, 2160): "4K"
        case (3440, 1440): "UW 1440p"
        case (2560, 1440): "1440p"
        case (2560, 1080): "UW 1080p"
        case (1920, 1080): "1080p"
        case (1280, 720): "720p"
        case (720, 576): "576p"
        case (720, 480), (640, 480): "480p"
        default: "\(width)×\(height)"
        }
    }

    // 59.94 -> "59.9", 60 -> "60", 143.99 -> "144"
    public static func formatRefresh(_ hz: Double) -> String {
        let rounded = hz.rounded()
        if abs(hz - rounded) < 0.03 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", (hz * 10).rounded(.down) / 10)
    }
}

// MARK: - aggregate signal state

public struct HDMISignalState: Sendable, Equatable {
    public var cableConnected: Bool?
    public var videoStable: Bool?
    public var timing: HDMITimingInfo?
    public var hdr: HDMIHDRMetadata?
    public var avi: AVIInfoFrame?
    public var spd: SPDInfoFrame?
    public var vtem: VTEMInfo?

    public init(cableConnected: Bool? = nil, videoStable: Bool? = nil, timing: HDMITimingInfo? = nil,
                hdr: HDMIHDRMetadata? = nil, avi: AVIInfoFrame? = nil, spd: SPDInfoFrame? = nil, vtem: VTEMInfo? = nil) {
        self.cableConnected = cableConnected
        self.videoStable = videoStable
        self.timing = timing
        self.hdr = hdr
        self.avi = avi
        self.spd = spd
        self.vtem = vtem
    }

    public static let unknown = HDMISignalState()

    public var hasSignal: Bool {
        cableConnected != false && videoStable != false && timing != nil
    }

    // transfer of the hdmi input itself (before the card does anything to it)
    public var inputTransfer: HDMIEOTF {
        guard let hdr, hdr.isHDR else { return .sdr }
        return hdr.transfer
    }

    public var sourceName: String? { spd?.displayName }

    public var isVRRActive: Bool { vtem?.vrrEnabled ?? false }

    // "PS5 • 4K 59.9Hz • HDR10" style
    public var telemetryLabel: String {
        var parts: [String] = []
        if let name = sourceName { parts.append(name) }
        if let timing { parts.append(timing.shortLabel) }
        switch inputTransfer {
        case .pq: parts.append("HDR10")
        case .hlg: parts.append("HLG")
        case .traditionalHDR: parts.append("HDR")
        case .sdr: if hasSignal { parts.append("SDR") }
        }
        if isVRRActive { parts.append("VRR") }
        return parts.joined(separator: " • ")
    }
}

// MARK: - parsers

public enum HDMIInfoFrameParser {
    public static let drmType: UInt8 = 0x87
    public static let aviType: UInt8 = 0x82
    public static let spdType: UInt8 = 0x83
    public static let empType: UInt8 = 0x7F

    // cta-861.3 drm infoframe is version 1 w/ a 26 byte payload (eotf, smd id, 24 byte descriptor). shorter
    // declared lengths are legal (no descriptor), anything longer isn't a drm frame
    public static let drmPayloadLengths: ClosedRange<Int> = 2...26
    public static let spdPayloadLengths: ClosedRange<Int> = 25...25

    // [type ver len pb1 ...] w/ the type (bit 7 optional), version 1 and an in range length that actually fits
    public static func isPackedInfoFrame(_ bytes: [UInt8], type: UInt8, lengths: ClosedRange<Int>) -> Bool {
        guard bytes.count >= 3, bytes[0] & 0x7F == type & 0x7F, bytes[1] == 0x01 else { return false }
        let declared = Int(bytes[2])
        return lengths.contains(declared) && bytes.count >= 3 + declared
    }

    // live AT_System_Get_HDRmetadata_cmd payload: always the 4k x's packed AT_DRM_INFO_T. returns nil when
    // the card has no drm infoframe at all (it zero fills = sdr source) or the bytes aren't a drm frame
    public static func parseDRM(_ bytes: [UInt8]) -> HDMIHDRMetadata? {
        guard bytes.contains(where: { $0 != 0 }),
              isPackedInfoFrame(bytes, type: drmType, lengths: drmPayloadLengths) else { return nil }
        return decodeDRM(bytes, pb1: 3, declaredLength: Int(bytes[2]), layout: .packedNoChecksum)
    }

    // a spec cta-861.3 frame w/ the checksum byte at offset 3 (other cards, hdmi analyzers, test vectors)
    public static func parseStandardCTADRM(_ bytes: [UInt8]) -> HDMIHDRMetadata? {
        guard bytes.count >= 4, bytes[0] & 0x7F == drmType & 0x7F, bytes[1] == 0x01,
              drmPayloadLengths.contains(Int(bytes[2])),
              InfoFrameLayoutDetector.hasValidChecksum(bytes, type: drmType, minimumLength: drmPayloadLengths.lowerBound) else { return nil }
        return decodeDRM(bytes, pb1: 4, declaredLength: Int(bytes[2]), layout: .withChecksum)
    }

    private static func decodeDRM(_ bytes: [UInt8], pb1: Int, declaredLength: Int, layout: InfoFrameLayout) -> HDMIHDRMetadata? {
        // never read past the payload the frame declares, trailing bytes belong to the card's struct
        let payload = Array(bytes.prefix(pb1 + declaredLength))
        guard let rawEOTF = payload.byte(at: pb1) else { return nil }
        let descriptorID = payload.byte(at: pb1 + 1) ?? 0
        var metadata = HDMIHDRMetadata(eotf: HDMIEOTF(rawValue: rawEOTF & 0x07),
                                       rawEOTF: rawEOTF & 0x07,
                                       descriptorID: descriptorID & 0x07,
                                       layout: layout,
                                       raw: bytes)

        // static metadata descriptor type 1, 24 bytes right after the descriptor id
        let base = pb1 + 2
        func u16(_ index: Int) -> Double? {
            payload.uint16LE(at: base + index * 2).map(Double.init)
        }
        guard (descriptorID & 0x07) == 0, let x0 = u16(0), let y0 = u16(1), let x1 = u16(2), let y1 = u16(3),
              let x2 = u16(4), let y2 = u16(5), let wx = u16(6), let wy = u16(7) else {
            return metadata
        }
        let primaries = [Chromaticity(x: x0 * 0.00002, y: y0 * 0.00002),
                         Chromaticity(x: x1 * 0.00002, y: y1 * 0.00002),
                         Chromaticity(x: x2 * 0.00002, y: y2 * 0.00002)]
        // cta-861.3 doesn't nail the r/g/b order down and sources differ (consoles usually send hevc's
        // g,b,r), so sort them by chromaticity: red has the biggest x, green the biggest y
        if primaries.allSatisfy({ $0 != .zero }) {
            let red = primaries.max { $0.x < $1.x }!
            let remaining = primaries.filter { $0 != red }
            let green = (remaining.isEmpty ? primaries : remaining).max { $0.y < $1.y }!
            let blue = primaries.first { $0 != red && $0 != green } ?? primaries.min { $0.y < $1.y }!
            metadata.red = red
            metadata.green = green
            metadata.blue = blue
        }
        metadata.whitePoint = Chromaticity(x: wx * 0.00002, y: wy * 0.00002)
        metadata.maxMasteringLuminance = u16(8) ?? 0
        metadata.minMasteringLuminance = (u16(9) ?? 0) * 0.0001
        metadata.maxCLL = u16(10) ?? 0
        metadata.maxFALL = u16(11) ?? 0
        return metadata
    }

    public static func parseAVI(_ bytes: [UInt8]) -> AVIInfoFrame? {
        guard bytes.count >= 5, bytes.contains(where: { $0 != 0 }) else { return nil }
        guard bytes[0] & 0x7F == aviType & 0x7F else {
            return decodeAVI(bytes, pb1: 0, layout: .headerless)
        }
        // the card always ships avi as [82 02 0d checksum pb1 ...], so pb1 sits at 4 even when the
        // checksum doesn't add up (we just flag it for the diagnostics panel)
        let checksumOK = InfoFrameLayoutDetector.hasValidChecksum(bytes, type: aviType, minimumLength: 5)
        return decodeAVI(bytes, pb1: 4, layout: checksumOK ? .withChecksum : .checksumMismatch)
    }

    private static func decodeAVI(_ bytes: [UInt8], pb1: Int, layout: InfoFrameLayout) -> AVIInfoFrame? {
        guard let b1 = bytes.byte(at: pb1), let b2 = bytes.byte(at: pb1 + 1),
              let b3 = bytes.byte(at: pb1 + 2), let b4 = bytes.byte(at: pb1 + 3) else { return nil }
        let b5 = bytes.byte(at: pb1 + 4) ?? 0
        let version = layout == .headerless ? 0 : bytes[1]

        // y2 (bit 7) only exists from avi v4 on
        let formatBits = version >= 4 ? (b1 >> 5) & 0x07 : (b1 >> 5) & 0x03
        let colorFormat = AVIInfoFrame.ColorFormat(rawValue: formatBits) ?? .rgb

        let c = (b2 >> 6) & 0x03
        let ec = (b3 >> 4) & 0x07
        let colorimetry: AVIInfoFrame.Colorimetry
        switch c {
        case 0: colorimetry = .noData
        case 1: colorimetry = .bt601
        case 2: colorimetry = .bt709
        default:
            switch ec {
            case 0: colorimetry = .xvYCC601
            case 1: colorimetry = .xvYCC709
            case 2: colorimetry = .sYCC601
            case 3: colorimetry = .opYCC601
            case 4: colorimetry = .opRGB
            case 5: colorimetry = .bt2020ConstantLuminance
            case 6: colorimetry = .bt2020
            default: colorimetry = .additional(bytes.byte(at: pb1 + 13).map { ($0 >> 4) & 0x0F } ?? 0)
            }
        }

        let quantization = AVIInfoFrame.Quantization(rawValue: (b3 >> 2) & 0x03) ?? .default
        let vic = version >= 3 ? b4 : (b4 & 0x7F)
        return AVIInfoFrame(version: version,
                            colorFormat: colorFormat,
                            colorimetry: colorimetry,
                            rgbQuantization: quantization,
                            yccQuantizationFull: ((b5 >> 6) & 0x03) == 1,
                            vic: vic,
                            itContent: (b3 & 0x80) != 0,
                            pixelRepetition: b5 & 0x0F,
                            layout: layout,
                            raw: bytes)
    }

    // live AT_HdmiRX_Get_SPD payload: the packed AT_SPD_INFO_T [83 01 19 vendor(8) product(16) type]
    public static func parseSPD(_ bytes: [UInt8]) -> SPDInfoFrame? {
        guard bytes.contains(where: { $0 != 0 }),
              isPackedInfoFrame(bytes, type: spdType, lengths: spdPayloadLengths) else { return nil }
        return decodeSPD(bytes, pb1: 3, layout: .packedNoChecksum)
    }

    // spec cta-861 spd w/ the checksum byte at offset 3
    public static func parseStandardCTASPD(_ bytes: [UInt8]) -> SPDInfoFrame? {
        guard bytes.count >= 4, bytes[0] & 0x7F == spdType & 0x7F, bytes[1] == 0x01,
              InfoFrameLayoutDetector.hasValidChecksum(bytes, type: spdType, minimumLength: spdPayloadLengths.lowerBound) else { return nil }
        return decodeSPD(bytes, pb1: 4, layout: .withChecksum)
    }

    private static func decodeSPD(_ bytes: [UInt8], pb1: Int, layout: InfoFrameLayout) -> SPDInfoFrame? {
        let vendor = asciiField(bytes, from: pb1, count: 8)
        let product = asciiField(bytes, from: pb1 + 8, count: 16)
        guard !vendor.isEmpty || !product.isEmpty else { return nil }
        return SPDInfoFrame(vendor: vendor,
                            product: product,
                            sourceType: bytes.byte(at: pb1 + 24) ?? 0,
                            layout: layout,
                            raw: bytes)
    }

    // hdmi 2.1 extended metadata packet carrying a vtem data set:
    //   [hb0 = 0x7f hb1 hb2] pb0 flags, pb1 rsvd, pb2 organization id, pb3-4 data set tag (be),
    //   pb5-6 data set length (be), pb7.. md0 md1 md2 md3
    // the vtem set is organization 1 (hdmi forum), tag 1, length >= 4. the 4k x hands back pb0 onwards w/o
    // the header bytes, and a zero emp header (+ a status byte) when the source isn't sending vtem at all
    public enum VTEMPayloadShape: Sendable, Equatable {
        case valid(pb0: Int)
        case empty
        case invalid
    }

    public static let vtemOrganizationID: UInt8 = 0x01
    public static let vtemDataSetTag: UInt16 = 0x0001
    public static let vtemMinimumDataSetLength = 4
    // one emp is 3 header + 28 payload bytes, the card's own struct is 12
    public static let vtemMaximumPayload = 32

    public static func classifyVTEM(_ bytes: [UInt8]) -> VTEMPayloadShape {
        guard bytes.count >= 8, bytes.count <= vtemMaximumPayload, !ATCommandID.looksLikeInfoFrame(bytes) else { return .invalid }
        let pb0 = bytes[0] == empType ? 3 : 0
        guard let organization = bytes.byte(at: pb0 + 2),
              let tag = bytes.uint16BE(at: pb0 + 3),
              let length = bytes.uint16BE(at: pb0 + 5) else { return .invalid }
        if organization == vtemOrganizationID, tag == vtemDataSetTag,
           Int(length) >= vtemMinimumDataSetLength, bytes.hasBytes(at: pb0 + 7, width: vtemMinimumDataSetLength) {
            return .valid(pb0: pb0)
        }
        // the "nothing to report" reply: a zero data set header (the card's own 12 byte reply is 11 zeros +
        // a status byte), w/ or w/o the emp header in front
        let header = bytes[pb0..<min(pb0 + 7, bytes.count)]
        return header.allSatisfy({ $0 == 0 }) ? .empty : .invalid
    }

    public static func parseVTEM(_ bytes: [UInt8]) -> VTEMInfo? {
        guard case .valid(let pb0) = classifyVTEM(bytes) else { return nil }
        let md0Index = pb0 + 7
        guard let md0 = bytes.byte(at: md0Index) else { return nil }
        let md1 = bytes.byte(at: md0Index + 1) ?? 0
        let md2 = bytes.byte(at: md0Index + 2) ?? 0
        let md3 = bytes.byte(at: md0Index + 3) ?? 0
        return VTEMInfo(vrrEnabled: md0 & 0x01 != 0,
                        mConst: md0 & 0x02 != 0,
                        qmsEnabled: md0 & 0x04 != 0,
                        fvaFactorM1: (md0 >> 4) & 0x0F,
                        baseVFront: md1,
                        baseRefreshRate: Int(md2 & 0x03) << 8 | Int(md3),
                        reducedBlanking: md2 & 0x04 != 0,
                        raw: bytes)
    }

    // AT_HdmiRX_GetRawTimingInfo: vActive @6, hActive @8, vFreq (centi-hz) @14, all u16 le
    public static func parseTiming(_ bytes: [UInt8]) -> HDMITimingInfo? {
        guard let vActive = bytes.uint16LE(at: 6),
              let hActive = bytes.uint16LE(at: 8),
              let centiHz = bytes.uint16LE(at: 14) else { return nil }
        guard vActive > 0, hActive > 0 else { return nil }
        return HDMITimingInfo(hActive: Int(hActive),
                              vActive: Int(vActive),
                              refreshHz: Double(centiHz) / 100.0,
                              hTotal: Int(bytes.uint16LE(at: 4) ?? 0),
                              vTotal: Int(bytes.uint16LE(at: 2) ?? 0),
                              raw: bytes)
    }

    // the u32 le "1 = yes" replies (cable connect, video stable, hdr2sdr status)
    public static func parseFlag(_ bytes: [UInt8]) -> Bool? {
        if let value = bytes.uint32LE(at: 0) { return value != 0 }
        if let first = bytes.first { return first != 0 }
        return nil
    }

    public static func parseSystemInfo(_ bytes: [UInt8]) -> String? {
        let text = asciiField(bytes, from: 0, count: bytes.count)
        return text.isEmpty ? nil : text
    }

    static func asciiField(_ bytes: [UInt8], from start: Int, count: Int) -> String {
        guard start < bytes.count, count > 0 else { return "" }
        let end = min(bytes.count, start + count)
        let scalars = bytes[start..<end].prefix { $0 != 0 }.map { byte -> Character in
            (0x20...0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : " "
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }

    // 16 bytes per row w/ offsets, for the raw hex panel
    public static func hexDump(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "(empty)" }
        return stride(from: 0, to: bytes.count, by: 16).map { offset in
            let row = bytes[offset..<min(offset + 16, bytes.count)]
            let hex = row.map { String(format: "%02X", $0) }.joined(separator: " ")
            return String(format: "%04X  ", offset) + hex
        }.joined(separator: "\n")
    }
}
