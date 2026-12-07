import Foundation
import simd

// cpu side reference implementations of everything the metal shader does, plus the capture format
// ranking. the shader mirrors these 1:1 so the unit tests here double as a sanity check for the gpu path

// MARK: - smpte st.2084 (pq)

public enum PQ {
    public static let m1 = 2610.0 / 16384.0
    public static let m2 = 2523.0 / 4096.0 * 128.0
    public static let c1 = 3424.0 / 4096.0
    public static let c2 = 2413.0 / 4096.0 * 32.0
    public static let c3 = 2392.0 / 4096.0 * 32.0
    public static let peakNits = 10_000.0

    // pq signal [0, 1] -> absolute nits [0, 10000]
    public static func eotf(_ signal: Double) -> Double {
        let p = pow(max(signal, 0), 1 / m2)
        let numerator = max(p - c1, 0)
        let denominator = c2 - c3 * p
        guard denominator > 0 else { return peakNits }
        return peakNits * pow(numerator / denominator, 1 / m1)
    }

    // absolute nits -> pq signal (aka the "oetf" everyone calls it, technically the inverse eotf)
    public static func inverseEOTF(nits: Double) -> Double {
        let y = min(max(nits / peakNits, 0), 1)
        let ym = pow(y, m1)
        return pow((c1 + c2 * ym) / (1 + c3 * ym), m2)
    }

    public static func oetf(nits: Double) -> Double { inverseEOTF(nits: nits) }
}

// MARK: - arib std-b67 / bt.2100 hlg

public enum HLG {
    public static let a = 0.17883277
    public static let b = 1 - 4 * a
    public static let c = 0.5 - a * log(4 * a)

    // bt.2020 luma weights, the ootf runs on these
    public static let lumaWeights = SIMD3<Double>(0.2627, 0.6780, 0.0593)

    // scene linear [0, 1] -> hlg signal
    public static func oetf(_ e: Double) -> Double {
        let e = max(e, 0)
        return e <= 1.0 / 12.0 ? sqrt(3 * e) : a * log(12 * e - b) + c
    }

    // hlg signal -> scene linear [0, 1]
    public static func inverseOETF(_ signal: Double) -> Double {
        let s = max(signal, 0)
        return s <= 0.5 ? (s * s) / 3 : (exp((s - c) / a) + b) / 12
    }

    // bt.2100 system gamma, 1.2 at the 1000 nit reference display
    public static func systemGamma(peakNits: Double) -> Double {
        1.2 + 0.42 * log10(max(peakNits, 1) / 1000)
    }

    // scene linear rgb -> display light in nits
    public static func ootf(_ rgb: SIMD3<Double>, peakNits: Double) -> SIMD3<Double> {
        let ys = max(simd_dot(lumaWeights, rgb), 0)
        let gamma = systemGamma(peakNits: peakNits)
        let scale = ys > 0 ? peakNits * pow(ys, gamma - 1) : 0
        return rgb * scale
    }
}

// MARK: - bt.1886 / sdr

public enum SDRTransfer {
    public static let gamma = 2.4

    public static func eotf(_ signal: Double) -> Double {
        pow(max(signal, 0), gamma)
    }
}

// MARK: - itu-r bt.2390 eetf

public enum BT2390 {
    // works in the pq domain like the spec says. returns the mapped pq signal
    // when the target is at least as bright as the source this is an exact identity
    public static func eetf(pq signal: Double,
                            sourcePeakNits: Double,
                            targetPeakNits: Double,
                            targetBlackNits: Double = 0) -> Double {
        guard targetPeakNits < sourcePeakNits else { return signal }
        let sourceMax = PQ.inverseEOTF(nits: sourcePeakNits)
        guard sourceMax > 0 else { return signal }

        let maxLum = PQ.inverseEOTF(nits: targetPeakNits) / sourceMax
        // pq(0 nits) is c1^m2 (~7e-7) not 0, so skip the lift entirely for a zero black instead of
        // nudging every pixel up a hair. also keeps this bit exact w/ the shader, which never lifts
        let minLum = targetBlackNits > 0 ? PQ.inverseEOTF(nits: targetBlackNits) / sourceMax : 0
        let e1 = min(max(signal / sourceMax, 0), 1)
        let kneeStart = max(1.5 * maxLum - 0.5, 0)

        var e2 = e1
        if e1 >= kneeStart {
            e2 = hermite(e1, kneeStart: kneeStart, maxLum: maxLum)
        }
        // optional black lift, zero target black == no-op
        let e3 = e2 + minLum * pow(1 - e2, 4)
        return e3 * sourceMax
    }

    // hermite spline from the knee to maxLum, matches slope 1 at the knee + 0 at the end
    static func hermite(_ e: Double, kneeStart ks: Double, maxLum: Double) -> Double {
        guard ks < 1 else { return min(e, maxLum) }
        let t = (e - ks) / (1 - ks)
        let t2 = t * t
        let t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ks
            + (t3 - 2 * t2 + t) * (1 - ks) * startSlope(kneeStart: ks, maxLum: maxLum)
            + (-2 * t3 + 3 * t2) * maxLum
    }

    // the spec spline assumes the knee sits above 0. once maxLum drops under 1/3 the knee clamps to 0 and a
    // unit start slope overshoots maxLum then bends back down (non monotonic), so the start tangent gets
    // flattened to the steepest slope that stays monotonic: 3 * maxLum. above the clamp it's exactly 1
    static func startSlope(kneeStart ks: Double, maxLum: Double) -> Double {
        ks > 0 ? 1 : min(1, 3 * max(maxLum, 0))
    }

    // convenience nits -> nits wrapper
    public static func toneMap(nits: Double, sourcePeakNits: Double, targetPeakNits: Double) -> Double {
        let mapped = eetf(pq: PQ.inverseEOTF(nits: nits), sourcePeakNits: sourcePeakNits, targetPeakNits: targetPeakNits)
        return PQ.eotf(mapped)
    }
}

// MARK: - content transfer

// what the decoded signal is encoded with. raw values are what the shader's modes.x expects
public enum ContentTransfer: UInt32, Sendable, Equatable, CaseIterable {
    case sdr = 0
    case pq = 1
    case hlg = 2

    public var label: String {
        switch self {
        case .sdr: "SDR"
        case .pq: "HDR10"
        case .hlg: "HLG"
        }
    }
}

// MARK: - edr helpers

public enum EDR {
    // absolute nits we can hit on this display, given how bright paper white is
    public static func targetPeakNits(headroom: Double, paperWhiteNits: Double) -> Double {
        max(headroom, 1) * max(paperWhiteNits, 1)
    }

    // extendedLinear* colorspaces treat 1.0 as sdr white, so nits / paper white is the buffer value
    public static func linearValue(nits: Double, paperWhiteNits: Double) -> Double {
        nits / max(paperWhiteNits, 1)
    }

    // when there's no metadata at all we guess the source was graded for a 4000 nit monitor, which is a
    // nice middle ground between hdr10's 1000 nit consoles and full 10k pq
    public static let defaultSourcePeakNits = 4000.0

    public static func sourcePeakNits(maxCLL: Double?, masteringMax: Double?) -> Double {
        let candidate = [maxCLL, masteringMax].compactMap { $0 }.first { $0 > 0 } ?? defaultSourcePeakNits
        return min(max(candidate, 400), PQ.peakNits)
    }

    // hlg is display referred: the ootf renders straight to whatever peak we hand it. we follow the display
    // inside the 400..2000 nit window bt.2100's gamma formula is defined for
    public static func hlgDisplayPeakNits(targetPeakNits: Double) -> Double {
        min(max(targetPeakNits, 400), 2000)
    }

    // sdr highlight boost stretches the top of sdr into at most this share of the spare edr headroom
    // (the shader hardcodes the same 0.6, keep them in sync)
    public static let sdrBoostHeadroomShare = 0.6

    // the brightest thing the sdr path can produce: paper white, plus the boosted white when boost is on
    public static func sdrPeakNits(paperWhiteNits: Double, targetPeakNits: Double, highlightBoost: Double) -> Double {
        let paper = max(paperWhiteNits, 1)
        let spare = max(targetPeakNits / paper - 1, 0)
        let boost = min(max(highlightBoost, 0), 1)
        return paper * (1 + boost * sdrBoostHeadroomShare * spare)
    }

    // the peak the bt.2390 roll-off (and the CAEDRMetadata fallback) should assume for this transfer
    //   pq:  the mastering metadata (or the 4000 nit guess)
    //   hlg: the ootf's own display peak, so hlg never gets tone mapped a second time
    //   sdr: paper white (+ boost), which always sits at or under the target so sdr stays an identity
    public static func effectiveSourcePeakNits(transfer: ContentTransfer,
                                               maxCLL: Double?,
                                               masteringMax: Double?,
                                               paperWhiteNits: Double,
                                               targetPeakNits: Double,
                                               sdrHighlightBoost: Double) -> Double {
        switch transfer {
        case .pq: sourcePeakNits(maxCLL: maxCLL, masteringMax: masteringMax)
        case .hlg: hlgDisplayPeakNits(targetPeakNits: targetPeakNits)
        case .sdr: sdrPeakNits(paperWhiteNits: paperWhiteNits, targetPeakNits: targetPeakNits, highlightBoost: sdrHighlightBoost)
        }
    }
}

// MARK: - cpu mirror of the present shader

// the same math HDRShaders.metal runs per pixel, minus scaling + dither. tests lean on this to pin down
// colour science decisions (sdr white == 1.0 edr, hlg not double tone mapped, ...) w/o a gpu
public enum DisplayPipelineReference {
    // non-linear signal -> absolute nits in bt.2020 (signalToNits in the shader)
    public static func nits(signal: SIMD3<Double>,
                            transfer: ContentTransfer,
                            primaries2020: Bool,
                            paperWhiteNits: Double,
                            targetPeakNits: Double,
                            sdrHighlightBoost: Double,
                            allowBoost: Bool = true) -> SIMD3<Double> {
        var nits: SIMD3<Double>
        switch transfer {
        case .pq:
            nits = SIMD3(PQ.eotf(signal.x), PQ.eotf(signal.y), PQ.eotf(signal.z))
        case .hlg:
            let clamped = simd_clamp(signal, SIMD3(repeating: 0), SIMD3(repeating: 1))
            let scene = SIMD3(HLG.inverseOETF(clamped.x), HLG.inverseOETF(clamped.y), HLG.inverseOETF(clamped.z))
            nits = HLG.ootf(scene, peakNits: EDR.hlgDisplayPeakNits(targetPeakNits: targetPeakNits))
        case .sdr:
            let clamped = simd_clamp(signal, SIMD3(repeating: 0), SIMD3(repeating: 1))
            var relative = SIMD3(SDRTransfer.eotf(clamped.x), SDRTransfer.eotf(clamped.y), SDRTransfer.eotf(clamped.z))
            if allowBoost, sdrHighlightBoost > 0 {
                let weights = primaries2020 ? HLG.lumaWeights : SIMD3<Double>(0.2126, 0.7152, 0.0722)
                let luma = simd_dot(relative, weights)
                let knee = 0.6
                if luma > knee {
                    let t = (luma - knee) / (1 - knee)
                    let spare = max(targetPeakNits / max(paperWhiteNits, 1) - 1, 0)
                    let extra = t * t * sdrHighlightBoost * spare * EDR.sdrBoostHeadroomShare
                    relative *= (luma + extra) / luma
                }
            }
            nits = relative * paperWhiteNits
        }
        if !primaries2020 {
            nits = ColorPrimaries.bt709ToBT2020(nits)
        }
        return simd_max(nits, SIMD3(repeating: 0))
    }

    // toneMapNits in the shader: maps max(r,g,b) and rescales the triplet so hue survives the roll-off
    public static func toneMap(_ nits: SIMD3<Double>, sourcePeakNits: Double, targetPeakNits: Double, curve: ToneMappingCurve) -> SIMD3<Double> {
        let nits = simd_max(nits, SIMD3(repeating: 0))
        switch curve {
        case .passthrough:
            return nits
        case .hardClip:
            return simd_min(nits, SIMD3(repeating: targetPeakNits))
        case .bt2390:
            let peak = nits.max()
            guard peak > 0, targetPeakNits < sourcePeakNits else {
                return simd_min(nits, SIMD3(repeating: max(targetPeakNits, sourcePeakNits)))
            }
            let mapped = BT2390.toneMap(nits: peak, sourcePeakNits: sourcePeakNits, targetPeakNits: targetPeakNits)
            return nits * (mapped / peak)
        }
    }

    // the whole extended linear edr path for one pixel: 1.0 == paper white
    public static func linearEDR(signal: SIMD3<Double>,
                                 transfer: ContentTransfer,
                                 primaries2020: Bool,
                                 settings: RenderSettings,
                                 headroom: Double,
                                 maxCLL: Double? = nil,
                                 masteringMax: Double? = nil) -> SIMD3<Double> {
        let paper = settings.paperWhiteNits
        let target = EDR.targetPeakNits(headroom: headroom, paperWhiteNits: paper)
        let source = EDR.effectiveSourcePeakNits(transfer: transfer, maxCLL: maxCLL, masteringMax: masteringMax,
                                                 paperWhiteNits: paper, targetPeakNits: target,
                                                 sdrHighlightBoost: settings.sdrHighlightBoost)
        let nits = nits(signal: signal, transfer: transfer, primaries2020: primaries2020, paperWhiteNits: paper,
                        targetPeakNits: target, sdrHighlightBoost: settings.sdrHighlightBoost)
        return toneMap(nits, sourcePeakNits: source, targetPeakNits: target, curve: settings.toneMappingCurve) / paper
    }
}

// MARK: - ycbcr

public enum YCbCrMatrix: String, Codable, Sendable, CaseIterable {
    case bt709
    case bt2020
    case bt601

    public var coefficients: (kr: Double, kb: Double) {
        switch self {
        case .bt709: (0.2126, 0.0722)
        case .bt2020: (0.2627, 0.0593)
        case .bt601: (0.299, 0.114)
        }
    }

    public var label: String {
        switch self {
        case .bt709: "BT.709"
        case .bt2020: "BT.2020 NCL"
        case .bt601: "BT.601"
        }
    }

    // (y', cb, cr) w/ y' in [0,1] and cb/cr in [-0.5, 0.5] -> r'g'b'
    public var toRGB: simd_double3x3 {
        let (kr, kb) = coefficients
        let kg = 1 - kr - kb
        // simd matrices are column major: columns are the y', cb, cr contributions
        return simd_double3x3(columns: (
            SIMD3<Double>(1, 1, 1),
            SIMD3<Double>(0, -2 * kb * (1 - kb) / kg, 2 * (1 - kb)),
            SIMD3<Double>(2 * (1 - kr), -2 * kr * (1 - kr) / kg, 0)
        ))
    }
}

public enum QuantizationRange: String, Codable, Sendable, CaseIterable {
    case limited
    case full
}

// folds range expansion + the ycbcr matrix into one affine transform the shader can run as 3 dot products:
//   rgb.c = dot(row_c.xyz, texel) + row_c.w
// where texel is the raw normalized value the texture hands back (r8Unorm / r16Unorm / ...)
public struct YCbCrDecodeTransform: Sendable, Equatable {
    public var rowR: SIMD4<Float>
    public var rowG: SIMD4<Float>
    public var rowB: SIMD4<Float>

    public static let identity = YCbCrDecodeTransform(rowR: SIMD4(1, 0, 0, 0), rowG: SIMD4(0, 1, 0, 0), rowB: SIMD4(0, 0, 1, 0))

    // bitDepth = significant bits, containerBits = bits per component in memory (8 or 16)
    // 10 bit p010 style formats park the value in the msbs of 16, which the code scale accounts for
    public static func make(matrix: YCbCrMatrix, range: QuantizationRange, bitDepth: Int, containerBits: Int) -> YCbCrDecodeTransform {
        let n = Double(bitDepth)
        let containerMax = pow(2, Double(containerBits)) - 1
        let msbShift = pow(2, Double(containerBits - bitDepth))
        let codeScale = containerMax / msbShift // normalized texel -> integer code value

        let lumaScale: Double, lumaOffset: Double, chromaScale: Double, chromaOffset: Double
        switch range {
        case .limited:
            let unit = pow(2, n - 8)
            lumaScale = codeScale / (219 * unit)
            lumaOffset = -16 * unit / (219 * unit)
            chromaScale = codeScale / (224 * unit)
            chromaOffset = -128 * unit / (224 * unit)
        case .full:
            let maxCode = pow(2, n) - 1
            lumaScale = codeScale / maxCode
            lumaOffset = 0
            chromaScale = codeScale / maxCode
            chromaOffset = -pow(2, n - 1) / maxCode
        }

        let m = matrix.toRGB.transpose // rows now
        let scale = SIMD3<Double>(lumaScale, chromaScale, chromaScale)
        let offset = SIMD3<Double>(lumaOffset, chromaOffset, chromaOffset)
        func row(_ r: SIMD3<Double>) -> SIMD4<Float> {
            let s = r * scale
            return SIMD4<Float>(Float(s.x), Float(s.y), Float(s.z), Float(simd_dot(r, offset)))
        }
        return YCbCrDecodeTransform(rowR: row(m[0]), rowG: row(m[1]), rowB: row(m[2]))
    }

    public func apply(_ texel: SIMD3<Double>) -> SIMD3<Double> {
        func dot(_ row: SIMD4<Float>) -> Double {
            Double(row.x) * texel.x + Double(row.y) * texel.y + Double(row.z) * texel.z + Double(row.w)
        }
        return SIMD3(dot(rowR), dot(rowG), dot(rowB))
    }
}

// MARK: - gamut

public enum ColorPrimaries {
    // bt.2087 linear bt.709 -> bt.2020, rows
    public static let bt709ToBT2020Rows: [SIMD3<Double>] = [
        SIMD3(0.627403896, 0.329283039, 0.043313065),
        SIMD3(0.069097289, 0.919540395, 0.011362316),
        SIMD3(0.016391439, 0.088013308, 0.895595253),
    ]

    public static func bt709ToBT2020(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(simd_dot(bt709ToBT2020Rows[0], rgb), simd_dot(bt709ToBT2020Rows[1], rgb), simd_dot(bt709ToBT2020Rows[2], rgb))
    }
}

// MARK: - pixel formats

public enum FourCC {
    public static func string(_ code: UInt32) -> String {
        let bytes = [UInt8(code >> 24 & 0xFF), UInt8(code >> 16 & 0xFF), UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)]
        if bytes.allSatisfy({ (0x20...0x7E).contains($0) }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(format: "0x%08X", code)
    }

    public static func code(_ string: String) -> UInt32 {
        string.utf8.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    public static let nv12VideoRange: UInt32 = 0x3432_3076 // '420v'
    public static let nv12FullRange: UInt32 = 0x3432_3066 // '420f'
    public static let yuvs: UInt32 = 0x7975_7673 // 'yuvs' Y0 Cb Y1 Cr
    public static let uyvy: UInt32 = 0x3276_7579 // '2vuy' Cb Y0 Cr Y1
    public static let p010VideoRange: UInt32 = 0x7834_3230 // 'x420'
    public static let p010FullRange: UInt32 = 0x7866_3230 // 'xf20'
    public static let p210VideoRange: UInt32 = 0x7834_3232 // 'x422'
    public static let p210FullRange: UInt32 = 0x7866_3232 // 'xf22'
    public static let p410VideoRange: UInt32 = 0x7834_3434 // 'x444'
    public static let p410FullRange: UInt32 = 0x7866_3434 // 'xf44'
    public static let v210: UInt32 = 0x7632_3130 // 'v210'
    public static let p010Literal: UInt32 = 0x7030_3130 // 'p010' (some 3rd party drivers)
    public static let bgra: UInt32 = 0x4247_5241 // 'BGRA'
    public static let mjpegDMB1: UInt32 = 0x646D_6231 // 'dmb1'
    public static let mjpegJPEG: UInt32 = 0x6A70_6567 // 'jpeg'
}

public enum ChromaSubsampling: String, Sendable, Codable {
    case yuv420 = "4:2:0"
    case yuv422 = "4:2:2"
    case yuv444 = "4:4:4"
    case rgb = "RGB"
}

public struct PixelFormatTraits: Sendable, Equatable {
    public var bitDepth: Int
    public var chroma: ChromaSubsampling
    public var isFullRange: Bool?
    public var shortName: String

    public static func traits(for code: UInt32) -> PixelFormatTraits {
        switch code {
        case FourCC.nv12VideoRange: .init(bitDepth: 8, chroma: .yuv420, isFullRange: false, shortName: "NV12")
        case FourCC.nv12FullRange: .init(bitDepth: 8, chroma: .yuv420, isFullRange: true, shortName: "NV12 full")
        case FourCC.yuvs: .init(bitDepth: 8, chroma: .yuv422, isFullRange: false, shortName: "YUY2 4:2:2")
        case FourCC.uyvy: .init(bitDepth: 8, chroma: .yuv422, isFullRange: false, shortName: "UYVY 4:2:2")
        case FourCC.p010VideoRange, FourCC.p010Literal: .init(bitDepth: 10, chroma: .yuv420, isFullRange: false, shortName: "P010 10-bit")
        case FourCC.p010FullRange: .init(bitDepth: 10, chroma: .yuv420, isFullRange: true, shortName: "P010 10-bit full")
        case FourCC.p210VideoRange: .init(bitDepth: 10, chroma: .yuv422, isFullRange: false, shortName: "P210 10-bit 4:2:2")
        case FourCC.p210FullRange: .init(bitDepth: 10, chroma: .yuv422, isFullRange: true, shortName: "P210 10-bit 4:2:2 full")
        case FourCC.p410VideoRange: .init(bitDepth: 10, chroma: .yuv444, isFullRange: false, shortName: "P410 10-bit 4:4:4")
        case FourCC.p410FullRange: .init(bitDepth: 10, chroma: .yuv444, isFullRange: true, shortName: "P410 10-bit 4:4:4 full")
        case FourCC.v210: .init(bitDepth: 10, chroma: .yuv422, isFullRange: false, shortName: "v210 10-bit 4:2:2")
        case FourCC.bgra: .init(bitDepth: 8, chroma: .rgb, isFullRange: true, shortName: "BGRA")
        default: .init(bitDepth: 8, chroma: .yuv420, isFullRange: nil, shortName: FourCC.string(code))
        }
    }

    // formats the metal renderer samples directly w/o asking avfoundation to convert
    public static let directlyRenderable: Set<UInt32> = [
        FourCC.nv12VideoRange, FourCC.nv12FullRange,
        FourCC.p010VideoRange, FourCC.p010FullRange,
        FourCC.p210VideoRange, FourCC.p210FullRange,
        FourCC.p410VideoRange, FourCC.p410FullRange,
        FourCC.yuvs, FourCC.uyvy, FourCC.bgra,
    ]

    // what to ask the video output for, picked from what it *actually* offers for the active format:
    // the native format when the renderer samples it directly (no conversion, no scaler), otherwise the
    // closest renderable one - keeping 10 bit whenever the device has it. nil == nothing we can draw, which
    // the caller surfaces as a recoverable error instead of blindly asking for nv12
    public static func preferredOutputFormat(native: UInt32, available: [UInt32]) -> UInt32? {
        if directlyRenderable.contains(native), available.contains(native) { return native }
        let nativeTraits = traits(for: native)
        let ladder: [UInt32] = nativeTraits.bitDepth >= 10
            ? [FourCC.p210VideoRange, FourCC.p010VideoRange, FourCC.p010FullRange, FourCC.p410VideoRange, FourCC.nv12VideoRange, FourCC.yuvs, FourCC.bgra]
            : [FourCC.nv12VideoRange, FourCC.yuvs, FourCC.uyvy, FourCC.nv12FullRange, FourCC.bgra]
        if let pick = ladder.first(where: available.contains) { return pick }
        // anything else renderable beats giving up
        return available.first(where: directlyRenderable.contains)
    }
}

// MARK: - frame rate ranges

// one AVFrameRateRange in fps. uvc cards list discrete rates (min == max), continuity cameras + some
// webcams list continuous ranges like 1...60
public struct FrameRateRange: Sendable, Hashable {
    public var minFPS: Double
    public var maxFPS: Double

    public init(minFPS: Double, maxFPS: Double) {
        self.minFPS = min(minFPS, maxFPS)
        self.maxFPS = max(minFPS, maxFPS)
    }

    public static func discrete(_ fps: Double) -> FrameRateRange {
        FrameRateRange(minFPS: fps, maxFPS: fps)
    }

    public static let tolerance = 0.01

    public var isContinuous: Bool { maxFPS - minFPS > Self.tolerance }

    public func contains(_ fps: Double) -> Bool {
        fps >= minFPS - Self.tolerance && fps <= maxFPS + Self.tolerance
    }
}

// exact rational frame duration, ntsc rates come out as 1001 / n * 1000 so 59.94 really is 59.94
public struct FrameDuration: Sendable, Equatable {
    public var value: Int64
    public var timescale: Int32

    public init(value: Int64, timescale: Int32) {
        self.value = value
        self.timescale = timescale
    }

    public var seconds: Double { Double(value) / Double(timescale) }
    public var fps: Double { Double(timescale) / Double(value) }

    public static func make(fps: Double) -> FrameDuration {
        guard fps.isFinite, fps > 0 else { return FrameDuration(value: 1, timescale: 60) }
        let rounded = fps.rounded()
        if abs(fps - rounded) < 0.001 {
            return FrameDuration(value: 1, timescale: Int32(clamping: Int(rounded)))
        }
        let ntsc = fps * 1.001
        if abs(ntsc - ntsc.rounded()) < 0.005 {
            return FrameDuration(value: 1001, timescale: Int32(clamping: Int(ntsc.rounded() * 1000)))
        }
        return FrameDuration(value: 1000, timescale: Int32(clamping: Int((fps * 1000).rounded())))
    }
}

public enum FrameRateSelection: Sendable, Equatable {
    // use the range's own minFrameDuration as is (its fastest end, the only choice for a discrete range)
    case fastestEnd(rangeIndex: Int)
    // use the range's own maxFrameDuration as is
    case slowestEnd(rangeIndex: Int)
    // somewhere inside a continuous range: lock to exactly this duration (clamp it into the range)
    case exact(rangeIndex: Int, duration: FrameDuration)

    public var rangeIndex: Int {
        switch self {
        case .fastestEnd(let index), .slowestEnd(let index), .exact(let index, _): index
        }
    }
}

public enum FrameRateSelector {
    // continuous ranges that contain the rate get it exactly, otherwise the discrete endpoint closest to it
    public static func select(fps: Double, ranges: [FrameRateRange]) -> FrameRateSelection? {
        guard !ranges.isEmpty, fps.isFinite, fps > 0 else { return ranges.isEmpty ? nil : .fastestEnd(rangeIndex: fastestIndex(ranges)) }
        if let index = ranges.firstIndex(where: { $0.isContinuous && $0.contains(fps) }) {
            let range = ranges[index]
            if abs(fps - range.maxFPS) <= FrameRateRange.tolerance { return .fastestEnd(rangeIndex: index) }
            if abs(fps - range.minFPS) <= FrameRateRange.tolerance { return .slowestEnd(rangeIndex: index) }
            return .exact(rangeIndex: index, duration: .make(fps: fps))
        }
        var best = 0
        var bestDistance = Double.infinity
        for (index, range) in ranges.enumerated() {
            let distance = abs(range.maxFPS - fps)
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return .fastestEnd(rangeIndex: best)
    }

    private static func fastestIndex(_ ranges: [FrameRateRange]) -> Int {
        ranges.indices.max { ranges[$0].maxFPS < ranges[$1].maxFPS } ?? 0
    }
}

// MARK: - capture format ranking

public struct CaptureTarget: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var frameRate: Double

    public init(width: Int, height: Int, frameRate: Double) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    public var pixelCount: Int { width * height }
}

public struct CaptureFormatCandidate: Sendable, Hashable, Identifiable {
    public enum Family: Int, Sendable, Comparable {
        case tenBit = 0
        case uncompressed420 = 1
        case uncompressed422 = 2
        case uncompressedRGB = 3
        case compressed = 4

        public static func < (lhs: Family, rhs: Family) -> Bool { lhs.rawValue < rhs.rawValue }

        public var sectionTitle: String {
            switch self {
            case .tenBit: "10-bit"
            case .uncompressed420: "Uncompressed NV12 4:2:0"
            case .uncompressed422: "Uncompressed YUY2 4:2:2"
            case .uncompressedRGB: "Uncompressed RGB"
            case .compressed: "MJPEG (decompressed)"
            }
        }
    }

    public var formatIndex: Int
    public var width: Int
    public var height: Int
    // fastest rate of every range, fastest first (what the picker shows + discrete ranking uses)
    public var frameRates: [Double]
    // the device's real ranges, so continuous ones aren't collapsed to their max
    public var frameRateRanges: [FrameRateRange]
    public var pixelFormat: UInt32
    public var decompressedFrom: UInt32?

    public init(formatIndex: Int, width: Int, height: Int, frameRates: [Double], pixelFormat: UInt32, decompressedFrom: UInt32? = nil) {
        self.init(formatIndex: formatIndex, width: width, height: height,
                  frameRateRanges: frameRates.map(FrameRateRange.discrete), pixelFormat: pixelFormat, decompressedFrom: decompressedFrom)
    }

    public init(formatIndex: Int, width: Int, height: Int, frameRateRanges: [FrameRateRange], pixelFormat: UInt32, decompressedFrom: UInt32? = nil) {
        self.formatIndex = formatIndex
        self.width = width
        self.height = height
        self.frameRateRanges = frameRateRanges
        self.frameRates = frameRateRanges.map(\.maxFPS).sorted(by: >)
        self.pixelFormat = pixelFormat
        self.decompressedFrom = decompressedFrom
    }

    public var id: String {
        "\(formatIndex):\(FourCC.string(pixelFormat)):\(width)x\(height)\(isCompressedSource ? ":mjpeg" : "")"
    }

    public var traits: PixelFormatTraits { .traits(for: pixelFormat) }
    public var maxFrameRate: Double { frameRates.first ?? 0 }
    public var isCompressedSource: Bool { decompressedFrom != nil }
    public var isCompressed: Bool { isCompressedSource }
    public var pixelCount: Int { width * height }
    public var isTenBit: Bool { traits.bitDepth >= 10 && !isCompressedSource }

    public var family: Family {
        if isCompressedSource { return .compressed }
        if traits.bitDepth >= 10 { return .tenBit }
        switch traits.chroma {
        case .yuv420: return .uncompressed420
        case .yuv422, .yuv444: return .uncompressed422
        case .rgb: return .uncompressedRGB
        }
    }

    public var encodingLabel: String {
        isCompressedSource ? "MJPEG" : traits.shortName
    }

    // "4K 60 NV12 (Uncompressed)" / "4K 144 MJPEG"
    public var label: String {
        let res = HDMITimingInfo.resolutionLabel(width: width, height: height)
        let fps = HDMITimingInfo.formatRefresh(maxFrameRate)
        if isCompressedSource { return "\(res) \(fps) MJPEG" }
        return "\(res) \(fps) \(traits.shortName) (Uncompressed)"
    }
}

// MARK: - usb bandwidth

// macos' uvc stack hits a hard wall for uncompressed video way below the usb link rate. uvc_bench on
// apple silicon w/ the 4k x tops out at 460-462 MB/s no matter which mode you ask for:
//   2560x1440 420v 59.94 -> 59.88 fps / 331 MB/s / 0 drops
//   3440x1440 420v 59.94 -> 59.38 fps / 441 MB/s / 0 drops
//   3840x2160 420v 29.97 -> 30.00 fps / 373 MB/s / 0 drops
//   2560x1440 420v 120   -> 83.38 fps / 461 MB/s
//   1920x1080 yuvs 144   -> 111.50 fps / 462 MB/s
//   1920x1080 420v 240   -> 147.75 fps / 460 MB/s
// so 4k60 nv12 (746 MB/s) can only ever run at ~37 fps. ranking budgets a conservative 445 MB/s, the
// picker's "~N fps max" estimates use the measured wall
public enum CaptureBandwidth {
    public static let measuredCeilingBytesPerSecond = 460_000_000.0
    public static let uncompressedBudgetBytesPerSecond = 445_000_000.0

    // bytes per pixel on the wire for an uncompressed fourcc (16 bit containers for the 10 bit ones)
    public static func bytesPerPixel(_ code: UInt32) -> Double {
        if code == FourCC.v210 { return 16.0 / 6.0 }
        let traits = PixelFormatTraits.traits(for: code)
        let container = traits.bitDepth > 8 ? 2.0 : 1.0
        switch traits.chroma {
        case .yuv420: return 1.5 * container
        case .yuv422: return 2 * container
        case .yuv444: return 3 * container
        case .rgb: return 4
        }
    }

    // one frame's worth of usb payload, nil for mjpeg (size depends on the picture + it's tiny anyway)
    public static func frameBytes(_ candidate: CaptureFormatCandidate) -> Double? {
        guard !candidate.isCompressedSource else { return nil }
        return Double(candidate.pixelCount) * bytesPerPixel(candidate.pixelFormat)
    }

    public static func bytesPerSecond(_ candidate: CaptureFormatCandidate, fps: Double) -> Double? {
        frameBytes(candidate).map { $0 * max(fps, 0) }
    }

    // fastest rate the link can really carry this format at, nil == not bandwidth bound (mjpeg)
    public static func maxFrameRate(_ candidate: CaptureFormatCandidate, budget: Double = uncompressedBudgetBytesPerSecond) -> Double? {
        guard let bytes = frameBytes(candidate), bytes > 0 else { return nil }
        return budget / bytes
    }

    // what you actually get when you lock the card to `fps`: min(fps, budget / frame size)
    public static func deliverableFrameRate(_ candidate: CaptureFormatCandidate, at fps: Double,
                                            budget: Double = uncompressedBudgetBytesPerSecond) -> Double {
        guard let ceiling = maxFrameRate(candidate, budget: budget) else { return fps }
        return min(fps, ceiling)
    }

    // the format can't run at its own advertised max over macos uvc (4k60 nv12 -> "~37 fps max on Mac")
    public static func isBandwidthLimited(_ candidate: CaptureFormatCandidate, at fps: Double? = nil) -> Bool {
        guard let ceiling = maxFrameRate(candidate, budget: measuredCeilingBytesPerSecond) else { return false }
        return ceiling < (fps ?? candidate.maxFrameRate) - 0.5
    }

    // fastest supported rate that fits under the usb budget when `desiredFPS` doesn't (e.g. 4k60 nv12 ->
    // 29.97 / 30 fps at 373 MB/s). nil when `desiredFPS` already fits cleanly
    public static func highestSafeFrameRate(for candidate: CaptureFormatCandidate,
                                            at desiredFPS: Double? = nil,
                                            budget: Double = uncompressedBudgetBytesPerSecond) -> Double? {
        guard !candidate.isCompressedSource else { return nil }
        let desired = desiredFPS ?? candidate.maxFrameRate
        guard isBandwidthLimited(candidate, at: desired),
              let ceiling = maxFrameRate(candidate, budget: budget) else { return nil }
        if let continuous = candidate.frameRateRanges.first(where: { $0.isContinuous && $0.minFPS <= ceiling }) {
            let capped = min(floor(ceiling), continuous.maxFPS)
            return capped >= continuous.minFPS && capped < desired - 0.5 ? capped : nil
        }
        let safe = candidate.frameRates.filter { $0 <= ceiling + 0.01 && $0 < desired - 0.5 }
        guard let fastest = safe.max() else { return nil }
        return pickRateMatchingClock(in: safe, near: fastest, sourceFPS: desiredFPS)
    }

    // when a discrete format offers both integer + ntsc pairs (30.00 + 29.97), match the hdmi clock so a
    // 59.94 hz ps5 locks to 29.97 (exact 1:2, zero drift) and a 60.00 hz pc locks to 30.00
    fileprivate static func pickRateMatchingClock(in rates: [Double], near target: Double, sourceFPS: Double?) -> Double {
        let cluster = rates.filter { abs($0 - target) < 0.1 }
        guard cluster.count > 1, let sourceFPS, sourceFPS > 1 else { return target }
        let scaled = sourceFPS * 1.001
        let isNTSC = abs(scaled - scaled.rounded()) < 0.03 && abs(sourceFPS - sourceFPS.rounded()) > 0.02
        return isNTSC ? (cluster.min() ?? target) : (cluster.max() ?? target)
    }
}

// encodes either a bare format id ("17:420v:3840x2160") that follows hdmi refresh, or one pinned to a
// bandwidth-safe cap ("17:420v:3840x2160@30") so 4k30 uncompressed is one click away on a 60 hz console
public struct CaptureFormatSelection: Sendable, Hashable {
    public var formatID: String
    public var frameRateCap: Double?

    public init(formatID: String, frameRateCap: Double? = nil) {
        self.formatID = formatID
        if let cap = frameRateCap, cap.isFinite, cap > 1 {
            self.frameRateCap = cap
        } else {
            self.frameRateCap = nil
        }
    }

    public var rawID: String {
        guard let frameRateCap else { return formatID }
        let rounded = frameRateCap.rounded()
        if abs(frameRateCap - rounded) < 0.01 {
            return "\(formatID)@\(Int(rounded))"
        }
        return String(format: "%@@%.2f", formatID, frameRateCap)
    }

    public static func parse(_ raw: String) -> CaptureFormatSelection {
        guard let at = raw.lastIndex(of: "@") else {
            return CaptureFormatSelection(formatID: raw)
        }
        let id = String(raw[..<at])
        let ratePart = String(raw[raw.index(after: at)...])
        guard !id.isEmpty, let cap = Double(ratePart), cap.isFinite, cap > 1 else {
            return CaptureFormatSelection(formatID: raw)
        }
        return CaptureFormatSelection(formatID: id, frameRateCap: cap)
    }
}

public enum CaptureFormatRanker {
    // with no live hdmi timing we aim for the card's best uncompressed mode
    public static let defaultTarget = CaptureTarget(width: 3840, height: 2160, frameRate: 60)

    // the supported rate to lock the device to: the exact source rate when a continuous range covers it,
    // else the smallest discrete rate that still covers the source (so 59.94 sources get 59.94, not 60),
    // otherwise the fastest the format can do. an explicit `cap` pins it to the fastest rate <= cap
    // (picking 29.97 over 30.00 when the hdmi clock is ntsc 59.94)
    public static func frameRate(for candidate: CaptureFormatCandidate, target: CaptureTarget?, cap: Double? = nil) -> Double {
        if let cap, cap.isFinite, cap > 1 {
            if let continuous = candidate.frameRateRanges.first(where: { $0.isContinuous && $0.minFPS <= cap }) {
                let wanted = min(target?.frameRate ?? cap, cap)
                return min(max(wanted, continuous.minFPS), continuous.maxFPS)
            }
            let allowed = candidate.frameRates.filter { $0 <= cap + 0.06 }
            if let fastest = allowed.max() {
                return CaptureBandwidth.pickRateMatchingClock(in: allowed, near: fastest, sourceFPS: target?.frameRate)
            }
            return candidate.frameRates.min() ?? candidate.maxFrameRate
        }
        guard let target, target.frameRate > 0 else { return candidate.maxFrameRate }
        if candidate.frameRateRanges.contains(where: { $0.isContinuous && $0.contains(target.frameRate) }) {
            return target.frameRate
        }
        let covering = candidate.frameRates.filter { $0 >= target.frameRate - 0.06 }
        return covering.min() ?? candidate.maxFrameRate
    }

    // the rate that really arrives once the usb budget is taken into account
    public static func deliverableFrameRate(for candidate: CaptureFormatCandidate, target: CaptureTarget?,
                                            budget: Double = CaptureBandwidth.uncompressedBudgetBytesPerSecond) -> Double {
        CaptureBandwidth.deliverableFrameRate(candidate, at: frameRate(for: candidate, target: target), budget: budget)
    }

    // allowCompressed false (the default): mjpeg sinks below every uncompressed mode, it's only ever picked
    // when a device offers nothing else. true: mjpeg competes, a notch under uncompressed at the same
    // resolution + rate, so it only wins when it delivers frames uncompressed can't
    public static func score(_ candidate: CaptureFormatCandidate, target: CaptureTarget?, allowCompressed: Bool = false,
                             budget: Double = CaptureBandwidth.uncompressedBudgetBytesPerSecond) -> Double {
        let goal = target ?? defaultTarget
        var score = 0.0

        // 1. frames that really arrive, not the rate the format advertises. 4k60 nv12 over macos uvc is
        // ~37 fps, 1440p60 nv12 is a clean 60
        let delivered = deliverableFrameRate(for: candidate, target: goal, budget: budget)
        let coverage = delivered >= goal.frameRate - 0.06 ? 1.0 : min(delivered / max(goal.frameRate, 1), 1)
        score += 3000 * coverage

        // 2. real 10 bit is the whole point of an hdr viewer, as long as it actually gets thru the link
        if candidate.isTenBit { score += 4000 * coverage }

        // 3. uncompressed nv12 > yuy2 > rgb >> mjpeg (8 bit pq + jpeg blocks = banding soup)
        switch candidate.family {
        case .tenBit: score += 1500
        case .uncompressed420: score += 1500
        case .uncompressed422: score += 1400
        case .uncompressedRGB: score += 1300
        case .compressed: score += allowCompressed ? 1200 : -100_000
        }

        // 4. match the source aspect ratio first: never pick a 21:9 ultrawide mode (3440x1440, 2560x1080)
        // for a 16:9 console just bc it fits more pixels under the usb ceiling (that distorts / pillarboxes)
        let candidateAspect = Double(candidate.width) / Double(max(candidate.height, 1))
        let goalAspect = Double(goal.width) / Double(max(goal.height, 1))
        let aspectDelta = abs(candidateAspect - goalAspect) / max(goalAspect, 0.01)
        if aspectDelta <= 0.03 {
            score += 1200
        } else {
            score -= min(aspectDelta * 1500, 1200)
        }

        // 5. match the source resolution, slight penalty for having to upscale vs downscale
        if candidate.width == goal.width && candidate.height == goal.height {
            score += 1000
        } else {
            let ratio = Double(min(candidate.pixelCount, goal.pixelCount)) / Double(max(candidate.pixelCount, goal.pixelCount, 1))
            score += 1000 * ratio * (candidate.pixelCount >= goal.pixelCount ? 0.95 : 0.9)
        }

        // tie breakers: more delivered fps, more pixels
        score += delivered / 1000 + Double(candidate.pixelCount) / 1e10
        return score
    }

    public static func rank(_ candidates: [CaptureFormatCandidate], target: CaptureTarget?, allowCompressed: Bool = false,
                            budget: Double = CaptureBandwidth.uncompressedBudgetBytesPerSecond) -> [CaptureFormatCandidate] {
        candidates
            .map { ($0, score($0, target: target, allowCompressed: allowCompressed, budget: budget)) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    public static func best(_ candidates: [CaptureFormatCandidate], target: CaptureTarget?, allowCompressed: Bool = false,
                            budget: Double = CaptureBandwidth.uncompressedBudgetBytesPerSecond) -> CaptureFormatCandidate? {
        rank(candidates, target: target, allowCompressed: allowCompressed, budget: budget).first
    }
}
