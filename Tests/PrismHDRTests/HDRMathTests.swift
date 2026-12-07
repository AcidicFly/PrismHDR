import Foundation
import Testing
@testable import PrismHDRCore

// transfer functions, bt.2390 tone mapping + the ycbcr decode the shader runs
// reference pq numbers are the st 2084 values everybody quotes (100 nits ~ 0.508, 1000 ~ 0.752)

@Suite("pq (st 2084)")
struct PQTests {
    @Test("reference code values", arguments: [
        (100.0, 0.508078),
        (203.0, 0.580690),
        (1000.0, 0.751827),
        (4000.0, 0.902572),
        (10000.0, 1.0),
    ])
    func referenceValues(nits: Double, signal: Double) {
        #expect(isClose(PQ.inverseEOTF(nits: nits), signal, tolerance: 1e-5))
        #expect(isClose(PQ.eotf(signal), nits, tolerance: nits * 1e-4))
    }

    @Test("round trips across the whole range")
    func roundTrip() {
        for nits in [0.005, 0.1, 1, 48, 100, 203, 600, 1000, 1500, 4000, 9999] {
            let back = PQ.eotf(PQ.inverseEOTF(nits: nits))
            #expect(isClose(back, nits, tolerance: max(nits * 1e-9, 1e-9)), "round trip drifted at \(nits) nits")
        }
    }

    @Test("ends + out of range input clamp")
    func clamps() {
        #expect(PQ.eotf(0) == 0)
        #expect(PQ.eotf(-1) == 0)
        #expect(isClose(PQ.eotf(1), 10_000, tolerance: 1e-6))
        #expect(PQ.inverseEOTF(nits: 0) < 1e-6)
        #expect(PQ.inverseEOTF(nits: 20_000) == PQ.inverseEOTF(nits: 10_000))
        #expect(PQ.oetf(nits: 1000) == PQ.inverseEOTF(nits: 1000))
    }

    @Test("monotonic")
    func monotonic() {
        var previous = -1.0
        for step in 0...1000 {
            let value = PQ.eotf(Double(step) / 1000)
            #expect(value >= previous)
            previous = value
        }
    }
}

@Suite("hlg (bt.2100)")
struct HLGTests {
    @Test("oetf anchor points")
    func anchors() {
        #expect(HLG.oetf(0) == 0)
        #expect(isClose(HLG.oetf(1.0 / 12.0), 0.5, tolerance: 1e-12))
        #expect(isClose(HLG.oetf(1), 1, tolerance: 1e-6))
    }

    @Test("inverse oetf round trips both segments")
    func roundTrip() {
        for e in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(isClose(HLG.inverseOETF(HLG.oetf(e)), e, tolerance: 1e-9))
        }
    }

    @Test("system gamma is 1.2 at 1000 nits + grows w/ peak")
    func systemGamma() {
        #expect(isClose(HLG.systemGamma(peakNits: 1000), 1.2, tolerance: 1e-12))
        #expect(isClose(HLG.systemGamma(peakNits: 2000), 1.2 + 0.42 * log10(2.0), tolerance: 1e-12))
        #expect(HLG.systemGamma(peakNits: 400) < 1.2)
    }

    @Test("ootf maps scene white to the display peak")
    func ootf() {
        #expect(isClose(HLG.ootf(SIMD3(1, 1, 1), peakNits: 1000), SIMD3(1000, 1000, 1000), tolerance: 1e-9))
        #expect(HLG.ootf(SIMD3(0, 0, 0), peakNits: 1000) == SIMD3(0, 0, 0))
    }

    @Test("sdr gamma 2.4")
    func sdr() {
        #expect(SDRTransfer.eotf(1) == 1)
        #expect(isClose(SDRTransfer.eotf(0.5), pow(0.5, 2.4), tolerance: 1e-12))
        #expect(SDRTransfer.eotf(-0.1) == 0)
    }
}

@Suite("bt.2390 eetf")
struct BT2390Tests {
    @Test("identity when the display can show the whole source")
    func identityWhenTargetIsBrighter() {
        for signal in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(BT2390.eetf(pq: signal, sourcePeakNits: 1000, targetPeakNits: 2557.8) == signal)
            #expect(BT2390.eetf(pq: signal, sourcePeakNits: 1000, targetPeakNits: 1000) == signal)
        }
    }

    @Test("source peak lands exactly on the target peak")
    func peakMapping() {
        #expect(isClose(BT2390.toneMap(nits: 4000, sourcePeakNits: 4000, targetPeakNits: 1000), 1000, tolerance: 1e-6))
        #expect(isClose(BT2390.toneMap(nits: 10_000, sourcePeakNits: 10_000, targetPeakNits: 2557.8), 2557.8, tolerance: 1e-6))
    }

    @Test("below the knee nothing moves")
    func belowKnee() {
        // knee for 4000 -> 1000 sits around 500 nits (pq 0.677), so midtones + skin tones are untouched
        for nits in [0.5, 10, 100, 203, 300] {
            #expect(isClose(BT2390.toneMap(nits: nits, sourcePeakNits: 4000, targetPeakNits: 1000), nits, tolerance: nits * 1e-9))
        }
    }

    @Test("monotonic + never above the target peak")
    func monotonicAndBounded() {
        var previous = -1.0
        for step in 0...2000 {
            let nits = 10_000 * Double(step) / 2000
            let mapped = BT2390.toneMap(nits: nits, sourcePeakNits: 4000, targetPeakNits: 1000)
            #expect(mapped >= previous - 1e-9, "not monotonic at \(nits) nits")
            #expect(mapped <= 1000 + 1e-6, "overshot the display at \(nits) nits")
            previous = mapped
        }
    }

    @Test("knee is continuous")
    func kneeContinuity() {
        let sourceMax = PQ.inverseEOTF(nits: 4000)
        let maxLum = PQ.inverseEOTF(nits: 1000) / sourceMax
        let knee = (1.5 * maxLum - 0.5) * sourceMax
        let below = BT2390.eetf(pq: knee - 1e-7, sourcePeakNits: 4000, targetPeakNits: 1000)
        let above = BT2390.eetf(pq: knee + 1e-7, sourcePeakNits: 4000, targetPeakNits: 1000)
        #expect(abs(above - below) < 1e-6)
    }

    @Test("tiny targets (knee clamped to 0) stay monotonic + under the target")
    func hermiteGuard() {
        // maxLum < 1/3 (in pq terms, so only for really dim targets): the spec start slope of 1 would
        // overshoot maxLum and bend back down
        for (source, target) in [(10_000.0, 8.0), (4000.0, 5.0), (1000.0, 2.0)] {
            let maxLum = PQ.inverseEOTF(nits: target) / PQ.inverseEOTF(nits: source)
            #expect(maxLum < 1.0 / 3.0)
            #expect(BT2390.startSlope(kneeStart: 0, maxLum: maxLum) == 3 * maxLum)
            var previous = -1.0
            for step in 0...4000 {
                let nits = source * Double(step) / 4000
                let mapped = BT2390.toneMap(nits: nits, sourcePeakNits: source, targetPeakNits: target)
                #expect(mapped >= previous - 1e-9, "not monotonic at \(nits) nits for \(source) -> \(target)")
                #expect(mapped <= target * (1 + 1e-9), "overshot \(target) at \(nits) nits")
                previous = mapped
            }
            #expect(isClose(BT2390.toneMap(nits: source, sourcePeakNits: source, targetPeakNits: target), target, tolerance: target * 1e-6))
        }
        // above the clamp the slope is exactly the spec's 1
        #expect(BT2390.startSlope(kneeStart: 0.4, maxLum: 0.6) == 1)
    }

    @Test("target black lifts the floor to exactly that black")
    func blackLift() {
        let mapped = BT2390.eetf(pq: 0, sourcePeakNits: 1000, targetPeakNits: 500, targetBlackNits: 0.1)
        #expect(isClose(PQ.eotf(mapped), 0.1, tolerance: 1e-9))
    }
}

@Suite("edr helpers")
struct EDRTests {
    @Test("target peak + linear buffer values")
    func peakAndLinear() {
        #expect(isClose(EDR.targetPeakNits(headroom: 12.6, paperWhiteNits: 203), 2557.8, tolerance: 1e-9))
        #expect(EDR.targetPeakNits(headroom: 0.5, paperWhiteNits: 203) == 203)
        #expect(EDR.linearValue(nits: 203, paperWhiteNits: 203) == 1)
        #expect(EDR.linearValue(nits: 1000, paperWhiteNits: 100) == 10)
    }

    @Test("source peak picks maxcll, then mastering, then a 4000 nit guess")
    func sourcePeak() {
        #expect(EDR.sourcePeakNits(maxCLL: 1000, masteringMax: 4000) == 1000)
        #expect(EDR.sourcePeakNits(maxCLL: 0, masteringMax: 4000) == 4000)
        #expect(EDR.sourcePeakNits(maxCLL: nil, masteringMax: nil) == EDR.defaultSourcePeakNits)
        #expect(EDR.sourcePeakNits(maxCLL: 0, masteringMax: 0) == EDR.defaultSourcePeakNits)
        // silly metadata gets clamped into something tone mappable
        #expect(EDR.sourcePeakNits(maxCLL: 50, masteringMax: nil) == 400)
        #expect(EDR.sourcePeakNits(maxCLL: 20_000, masteringMax: nil) == 10_000)
    }

    @Test("effective source peak per transfer")
    func effectivePeak() {
        func peak(_ transfer: ContentTransfer, maxCLL: Double? = nil, mastering: Double? = nil,
                  paper: Double = 200, target: Double = 1000, boost: Double = 0) -> Double {
            EDR.effectiveSourcePeakNits(transfer: transfer, maxCLL: maxCLL, masteringMax: mastering,
                                        paperWhiteNits: paper, targetPeakNits: target, sdrHighlightBoost: boost)
        }
        // pq: the metadata, else the 4000 nit guess
        #expect(peak(.pq, maxCLL: 1000) == 1000)
        #expect(peak(.pq, mastering: 4000) == 4000)
        #expect(peak(.pq) == 4000)
        // hlg: the ootf's own display peak (follows the target inside 400...2000)
        #expect(peak(.hlg, target: 1000) == 1000)
        #expect(peak(.hlg, target: 5000) == 2000)
        #expect(peak(.hlg, paper: 200, target: 200) == 400)
        // sdr: paper white, or paper + the boost's share of the spare headroom. never above the target
        #expect(peak(.sdr) == 200)
        #expect(isClose(peak(.sdr, boost: 1), 200 * (1 + 0.6 * 4)))
        #expect(isClose(peak(.sdr, boost: 0.5), 200 * (1 + 0.5 * 0.6 * 4)))
        #expect(peak(.sdr, target: 150, boost: 1) == 200)
        for boost in stride(from: 0.0, through: 1.0, by: 0.1) {
            #expect(peak(.sdr, target: 1000, boost: boost) <= 1000)
        }
    }
}

// cpu mirror of the present shader: the colour science decisions the review pinned down
@Suite("display pipeline reference")
struct DisplayPipelineReferenceTests {
    private func settings(paper: Double, boost: Double = 0) -> RenderSettings {
        var s = RenderSettings()
        s.paperWhiteNits = paper
        s.sdrHighlightBoost = boost
        return s
    }

    @Test("sdr white is exactly 1.0 edr at 1x headroom (no roll-off squashing it)")
    func sdrWhiteAtOneX() {
        for paper in [100.0, 203.0, 300.0] {
            let out = DisplayPipelineReference.linearEDR(signal: SIMD3(repeating: 1), transfer: .sdr, primaries2020: false,
                                                         settings: settings(paper: paper), headroom: 1)
            #expect(isClose(out, SIMD3(repeating: 1), tolerance: 1e-9), "sdr white moved at \(paper) nits")
        }
        // and a mid grey is untouched too
        let grey = DisplayPipelineReference.linearEDR(signal: SIMD3(repeating: 0.5), transfer: .sdr, primaries2020: false,
                                                      settings: settings(paper: 203), headroom: 1)
        #expect(isClose(grey.x, SDRTransfer.eotf(0.5), tolerance: 1e-9))
    }

    @Test("sdr boost reaches its peak w/o being tone mapped back down")
    func sdrBoost() {
        let out = DisplayPipelineReference.linearEDR(signal: SIMD3(repeating: 1), transfer: .sdr, primaries2020: false,
                                                     settings: settings(paper: 200, boost: 1), headroom: 5)
        #expect(isClose(out.x, 1 + 0.6 * 4, tolerance: 1e-9))
    }

    @Test("hlg peak white lands on the hlg display peak, not tone mapped twice")
    func hlgPeak() {
        // paper 200 x 5 headroom = 1000 nit target -> hlg renders to 1000 nits = 5.0 edr
        let out = DisplayPipelineReference.linearEDR(signal: SIMD3(repeating: 1), transfer: .hlg, primaries2020: true,
                                                     settings: settings(paper: 200), headroom: 5)
        #expect(isClose(out, SIMD3(repeating: 5), tolerance: 1e-6))
        let nits = DisplayPipelineReference.nits(signal: SIMD3(repeating: 1), transfer: .hlg, primaries2020: true,
                                                 paperWhiteNits: 200, targetPeakNits: 1000, sdrHighlightBoost: 0)
        #expect(isClose(nits, SIMD3(repeating: 1000), tolerance: 1e-4))
    }

    @Test("pq 1000 nits w/ maxcll 1000 on a 1000 nit target is 5.0, a 4000 nit guess would dim it")
    func pqPeak() {
        let signal = SIMD3(repeating: PQ.inverseEOTF(nits: 1000))
        let out = DisplayPipelineReference.linearEDR(signal: signal, transfer: .pq, primaries2020: true,
                                                     settings: settings(paper: 200), headroom: 5, maxCLL: 1000)
        #expect(isClose(out, SIMD3(repeating: 5), tolerance: 1e-6))
        let guessed = DisplayPipelineReference.linearEDR(signal: signal, transfer: .pq, primaries2020: true,
                                                         settings: settings(paper: 200), headroom: 5)
        #expect(guessed.x < 5)
    }
}

// the swift side of the shader uniform blocks
@Suite("shader uniforms")
struct ShaderUniformTests {
    @Test("packed 4:2:2 maps one rgba8 texel per pixel pair")
    func packedWidth() {
        #expect(SourceLayout.packedTextureWidth(lumaWidth: 3840, bytesPerRow: 7680) == 1920)
        #expect(SourceLayout.packedTextureWidth(lumaWidth: 3, bytesPerRow: 8) == 2)
        #expect(SourceLayout.packedTextureWidth(lumaWidth: 3, bytesPerRow: 4) == 1)
        #expect(SourceLayout.packedTextureWidth(lumaWidth: 1920, bytesPerRow: 0) == 960)
        #expect(SourceLayout.packedYUVS.isPacked422 && SourceLayout.packed2VUY.isPacked422)
        #expect(!SourceLayout.biplanar.isPacked422 && !SourceLayout.rgb.isPacked422)
    }

    @Test("real downscales supersample, upscales get catmull-rom")
    func scalingModes() {
        #expect(ScalingMode.resolve(filter: .catmullRom, scale: 2) == .catmullRom)
        #expect(ScalingMode.resolve(filter: .catmullRom, scale: 1) == .bilinear)
        #expect(ScalingMode.resolve(filter: .catmullRom, scale: 0.5) == .supersample)
        #expect(ScalingMode.resolve(filter: .bilinear, scale: 0.74) == .supersample)
        #expect(ScalingMode.resolve(filter: .bilinear, scale: 0.8) == .bilinear)
        #expect(ScalingMode.resolve(filter: .nearest, scale: 0.25) == .nearest)
    }

    @Test("10 bit sources get a quarter of the 8 bit deband limits, half the grain")
    func tenBitDeband() {
        let parameters = DebandStrength.strong.parameters
        let eight = DecodeUniforms.debandVectors(parameters, bitDepth: 8, containerBits: 8, range: .limited)
        let ten = DecodeUniforms.debandVectors(parameters, bitDepth: 10, containerBits: 16, range: .limited)
        // same normalized step for one 8 bit code in both containers, then the 10 bit quarter on top
        let oneCode8 = 1 / 255.0
        #expect(eight.deband.x == 1 && ten.deband.x == 1)
        #expect(isClose(Double(eight.deband.w), oneCode8, tolerance: 1e-6))
        #expect(isClose(Double(eight.flat.x), parameters.flatCodes * oneCode8, tolerance: 1e-6))
        #expect(isClose(Double(eight.flat.z), parameters.spreadCodes * oneCode8, tolerance: 1e-6))
        #expect(isClose(Double(eight.guardLimits.x), parameters.guardCodes * oneCode8, tolerance: 1e-6))
        for (e, t) in [(eight.flat.x, ten.flat.x), (eight.flat.y, ten.flat.y), (eight.flat.z, ten.flat.z),
                       (eight.flat.w, ten.flat.w), (eight.guardLimits.x, ten.guardLimits.x), (eight.deband.w, ten.deband.w)] {
            #expect(isClose(Double(t), Double(e) * DecodeUniforms.tenBitThresholdScale, tolerance: 1e-5))
        }
        #expect(isClose(Double(ten.deband.z), Double(eight.deband.z) * DecodeUniforms.tenBitGrainScale, tolerance: 1e-5))
        #expect(ten.deband.y == eight.deband.y)
        // the black floor + shadow window stay in absolute signal terms (y 16 .. 64) for every depth
        #expect(isClose(Double(eight.guardLimits.z), 16 * oneCode8, tolerance: 1e-6))
        #expect(isClose(Double(eight.guardLimits.w), 64 * oneCode8, tolerance: 1e-6))
        #expect(isClose(Double(ten.guardLimits.z), 16 * oneCode8, tolerance: 1e-4))
        // full range + rgb sources have their black at 0
        #expect(DecodeUniforms.debandVectors(parameters, bitDepth: 8, containerBits: 8, range: .full).guardLimits.z == 0)
        #expect(DecodeUniforms.debandVectors(parameters, bitDepth: 8, containerBits: 8, range: .limited, isRGB: true).guardLimits.z == 0)
        #expect(DecodeUniforms.debandVectors(.off, bitDepth: 8, containerBits: 8, range: .limited) == .off)
        let off = DecodeUniforms.make(transform: .identity, width: 64, height: 64, layout: .biplanar, chromaNudge: .zero,
                                      deband: .off, bitDepth: 8, containerBits: 8, frameIndex: 0, seed: 0)
        #expect(!off.isDebandEnabled)
    }

    @Test("deband summary levels round up so edge pixels always have a block")
    func debandLevelSizes() {
        #expect(DecodeUniforms.debandLevelSize(width: 3840, height: 2160, block: DecodeUniforms.debandBlock) == (480, 270))
        #expect(DecodeUniforms.debandLevelSize(width: 3840, height: 2160, block: DecodeUniforms.debandCoarseBlock) == (120, 68))
        #expect(DecodeUniforms.debandLevelSize(width: 1, height: 1, block: 8) == (1, 1))
        #expect(DecodeUniforms.debandLevelSize(width: 0, height: 0, block: 32) == (1, 1))
    }

    @Test("rgb sources ask for neutral grain, frame index + seed ride along")
    func layoutWord() {
        let rgb = DecodeUniforms.make(transform: .identity, width: 1920, height: 1080, layout: .rgb, chromaNudge: .zero,
                                      deband: DebandStrength.subtle.parameters, bitDepth: 8, containerBits: 8, frameIndex: 7, seed: 99)
        #expect(rgb.layout == SIMD4(SourceLayout.rgb.rawValue, 7, 99, 1))
        let nv12 = DecodeUniforms.make(transform: .identity, width: 1920, height: 1080, layout: .biplanar, chromaNudge: .zero,
                                       deband: DebandStrength.subtle.parameters, bitDepth: 8, containerBits: 8, frameIndex: 8, seed: 99)
        #expect(nv12.layout.w == 0)
        #expect(nv12.layout.y == 8)
    }

    @Test("present uniforms carry the effective peak + hlg display peak, snapshots are clean")
    func presentUniforms() {
        var settings = RenderSettings()
        settings.paperWhiteNits = 200
        settings.sharpness = 0.5
        settings.splitCompare = true
        settings.falseColorHeatmap = true
        let live = PresentUniforms.make(sourceWidth: 1920, sourceHeight: 1080, viewportWidth: 3840, viewportHeight: 2160,
                                        transfer: .hlg, primaries2020: true, output: .linearEDR, settings: settings,
                                        targetPeakNits: 1000, sourcePeakNits: 1000, frameIndex: 3)
        #expect(live.luminance == SIMD4(200, 1000, 1000, 1000))
        #expect(live.flags == SIMD4(ScalingMode.catmullRom.rawValue, 1, 1, 3))
        #expect(live.params.x == 0.5)

        let snapshot = PresentUniforms.make(sourceWidth: 1920, sourceHeight: 1080, viewportWidth: 1920, viewportHeight: 1080,
                                            transfer: .hlg, primaries2020: true, output: .snapshotPQ, settings: settings,
                                            targetPeakNits: 1000, sourcePeakNits: 1000, frameIndex: 3)
        #expect(snapshot.params.x == 0)
        #expect(snapshot.flags.y == 0 && snapshot.flags.z == 0)
        #expect(snapshot.flags.x == ScalingMode.bilinear.rawValue)
    }
}

// encodes r'g'b' the way a capture card would, so the decode transform can be checked end to end
private func encode(_ rgb: SIMD3<Double>, matrix: YCbCrMatrix, range: QuantizationRange, bitDepth: Int, containerBits: Int) -> SIMD3<Double> {
    let (kr, kb) = matrix.coefficients
    let kg = 1 - kr - kb
    let y = kr * rgb.x + kg * rgb.y + kb * rgb.z
    let cb = (rgb.z - y) / (2 * (1 - kb))
    let cr = (rgb.x - y) / (2 * (1 - kr))
    let n = Double(bitDepth)
    let codes: SIMD3<Double>
    switch range {
    case .limited:
        let unit = pow(2, n - 8)
        codes = SIMD3((16 + 219 * y) * unit, (128 + 224 * cb) * unit, (128 + 224 * cr) * unit)
    case .full:
        let maxCode = pow(2, n) - 1
        let mid = pow(2, n - 1)
        codes = SIMD3(y * maxCode, mid + cb * maxCode, mid + cr * maxCode)
    }
    // msb aligned in the container (p010 style), then normalized like a unorm texture read
    let shift = pow(2, Double(containerBits - bitDepth))
    let containerMax = pow(2, Double(containerBits)) - 1
    return codes * shift / containerMax
}

@Suite("ycbcr decode transform")
struct YCbCrTests {
    @Test("8 bit limited: 235/128/128 is white, 16/128/128 is black")
    func limitedEightBit() {
        let transform = YCbCrDecodeTransform.make(matrix: .bt709, range: .limited, bitDepth: 8, containerBits: 8)
        let white = transform.apply(SIMD3(235, 128, 128) / 255)
        let black = transform.apply(SIMD3(16, 128, 128) / 255)
        #expect(isClose(white, SIMD3(1, 1, 1), tolerance: 1e-5))
        #expect(isClose(black, SIMD3(0, 0, 0), tolerance: 1e-5))
    }

    @Test("10 bit p010: 940/512/512 is white, 64/512/512 is black")
    func p010() {
        let transform = YCbCrDecodeTransform.make(matrix: .bt2020, range: .limited, bitDepth: 10, containerBits: 16)
        let white = transform.apply(SIMD3(940, 512, 512) * 64 / 65535)
        let black = transform.apply(SIMD3(64, 512, 512) * 64 / 65535)
        #expect(isClose(white, SIMD3(1, 1, 1), tolerance: 1e-5))
        #expect(isClose(black, SIMD3(0, 0, 0), tolerance: 1e-5))
    }

    @Test("8 bit full range: 255/128/128 is white")
    func fullEightBit() {
        let transform = YCbCrDecodeTransform.make(matrix: .bt709, range: .full, bitDepth: 8, containerBits: 8)
        #expect(isClose(transform.apply(SIMD3(255, 128, 128) / 255), SIMD3(1, 1, 1), tolerance: 1e-5))
        #expect(isClose(transform.apply(SIMD3(0, 128, 128) / 255), SIMD3(0, 0, 0), tolerance: 1e-5))
    }

    @Test("primaries survive encode -> decode for every matrix/range/depth combo",
          arguments: YCbCrMatrix.allCases, QuantizationRange.allCases)
    func roundTrip(matrix: YCbCrMatrix, range: QuantizationRange) {
        let colors: [SIMD3<Double>] = [
            SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1),
            SIMD3(1, 1, 0), SIMD3(0.25, 0.5, 0.75), SIMD3(0.58, 0.58, 0.58),
        ]
        for (bitDepth, container) in [(8, 8), (10, 16)] {
            let transform = YCbCrDecodeTransform.make(matrix: matrix, range: range, bitDepth: bitDepth, containerBits: container)
            for color in colors {
                let texel = encode(color, matrix: matrix, range: range, bitDepth: bitDepth, containerBits: container)
                let decoded = transform.apply(texel)
                #expect(isClose(decoded, color, tolerance: 2e-5), "\(matrix) \(range) \(bitDepth)bit drifted on \(color): \(decoded)")
            }
        }
    }

    @Test("bt.2020 and bt.709 really differ on saturated colours")
    func matricesDiffer() {
        let texel = encode(SIMD3(1, 0, 0), matrix: .bt2020, range: .limited, bitDepth: 8, containerBits: 8)
        let wrong = YCbCrDecodeTransform.make(matrix: .bt709, range: .limited, bitDepth: 8, containerBits: 8).apply(texel)
        #expect(!isClose(wrong, SIMD3(1, 0, 0), tolerance: 1e-2))
    }

    @Test("identity passes rgb through")
    func identity() {
        #expect(YCbCrDecodeTransform.identity.apply(SIMD3(0.1, 0.2, 0.3)) == SIMD3(0.1, 0.2, 0.3))
    }

    @Test("bt.709 -> bt.2020 keeps white + shrinks red")
    func gamutConversion() {
        #expect(isClose(ColorPrimaries.bt709ToBT2020(SIMD3(1, 1, 1)), SIMD3(1, 1, 1), tolerance: 1e-6))
        #expect(isClose(ColorPrimaries.bt709ToBT2020(SIMD3(1, 0, 0)), SIMD3(0.6274, 0.0691, 0.0164), tolerance: 1e-4))
    }
}

@Suite("pixel formats")
struct PixelFormatTests {
    @Test("fourcc strings both ways")
    func fourCC() {
        #expect(FourCC.string(FourCC.nv12VideoRange) == "420v")
        #expect(FourCC.string(FourCC.yuvs) == "yuvs")
        #expect(FourCC.string(FourCC.uyvy) == "2vuy")
        #expect(FourCC.string(FourCC.p010VideoRange) == "x420")
        #expect(FourCC.string(FourCC.mjpegDMB1) == "dmb1")
        #expect(FourCC.code("420v") == FourCC.nv12VideoRange)
        #expect(FourCC.code("xf20") == FourCC.p010FullRange)
        #expect(FourCC.string(1) == "0x00000001")
    }

    @Test("traits")
    func traits() {
        let p010 = PixelFormatTraits.traits(for: FourCC.p010VideoRange)
        #expect(p010.bitDepth == 10)
        #expect(p010.chroma == .yuv420)
        #expect(p010.isFullRange == false)
        #expect(PixelFormatTraits.traits(for: FourCC.p010FullRange).isFullRange == true)
        #expect(PixelFormatTraits.traits(for: FourCC.yuvs).chroma == .yuv422)
        #expect(PixelFormatTraits.traits(for: FourCC.v210).bitDepth == 10)
        #expect(PixelFormatTraits.traits(for: FourCC.mjpegDMB1).isFullRange == nil)
    }

    @Test("output format keeps 10 bit when it has to convert")
    func preferredOutput() {
        let available = [FourCC.nv12VideoRange, FourCC.p210VideoRange, FourCC.p010VideoRange, FourCC.yuvs]
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.v210, available: available) == FourCC.p210VideoRange)
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.p010Literal, available: [FourCC.p010VideoRange]) == FourCC.p010VideoRange)
        // nothing renderable on offer == no format, the capture service turns that into a real error
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.nv12VideoRange, available: []) == nil)
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.v210, available: [FourCC.v210]) == nil)
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.nv12VideoRange, available: [FourCC.bgra]) == FourCC.bgra)
        #expect(PixelFormatTraits.preferredOutputFormat(native: FourCC.mjpegDMB1, available: [FourCC.yuvs, FourCC.nv12VideoRange]) == FourCC.nv12VideoRange)
        #expect(!PixelFormatTraits.directlyRenderable.contains(FourCC.v210))
    }
}
