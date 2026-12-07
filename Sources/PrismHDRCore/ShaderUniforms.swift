import Foundation
import simd

// swift side of the uniform blocks in HDRShaders.metal. they live in core (not next to the renderer) so the
// gpu shader test builds its uniforms w/ the exact same code the app does. 16 byte vectors only, so the
// swift + metal layouts can't drift

// MARK: - enums the shader switches on

public enum SourceLayout: UInt32, Sendable, Equatable {
    case biplanar = 0
    // 'yuvs' Y0 Cb Y1 Cr, mapped as rgba8Unorm at half width + unpacked by hand
    case packedYUVS = 1
    case rgb = 2
    // '2vuy' Cb Y0 Cr Y1, same deal
    case packed2VUY = 3

    public var isPacked422: Bool { self == .packedYUVS || self == .packed2VUY }

    // one rgba8 texel per 2 pixel pair. odd widths round up when the row has the bytes for it
    public static func packedTextureWidth(lumaWidth: Int, bytesPerRow: Int) -> Int {
        let pairs = (lumaWidth + 1) / 2
        guard bytesPerRow > 0 else { return pairs }
        return max(min(pairs, bytesPerRow / 4), 1)
    }
}

public enum PresentOutput: UInt32, Sendable, Equatable {
    case linearEDR = 0
    case nativePQ = 1
    case snapshotPQ = 2
    case snapshotLinear = 3

    public var isSnapshot: Bool { self == .snapshotPQ || self == .snapshotLinear }
}

public enum ScalingMode: UInt32, Sendable, Equatable {
    case catmullRom = 0
    case bilinear = 1
    case nearest = 2
    // 4 tap supersampled box for real downscales, plain bilinear aliases + shimmers there
    case supersample = 3

    public static let supersampleBelowScale = 0.75

    // scale == output px per source px
    public static func resolve(filter: ScalingFilter, scale: Double) -> ScalingMode {
        switch filter {
        case .nearest:
            return .nearest
        case .bilinear:
            return scale < supersampleBelowScale ? .supersample : .bilinear
        case .catmullRom:
            // catmull-rom only pays off when upscaling, at 1:1 or below plain bilinear is exact / better
            if scale > 1.01 { return .catmullRom }
            return scale < supersampleBelowScale ? .supersample : .bilinear
        }
    }
}

// MARK: - pass 1: decode + deband

public struct DecodeUniforms: Sendable, Equatable {
    public var rowR: SIMD4<Float>
    public var rowG: SIMD4<Float>
    public var rowB: SIMD4<Float>
    public var sourceInfo: SIMD4<Float>   // xy luma size, zw 1 / size
    public var chromaInfo: SIMD4<Float>   // xy chroma siting nudge in luma px
    public var deband: SIMD4<Float>       // x 1 = mip guided deband on, y shadow boost, z grain, w one source code (texel units)
    public var debandFlat: SIMD4<Float>   // x/y 8x8 range soft limit lo / hi, z/w 32x32 drift lo / hi (texel units)
    public var debandGuard: SIMD4<Float>  // x/y pixel vs guide limit lo / hi, z luma black level, w shadow end (black + 48 codes)
    public var layout: SIMD4<UInt32>      // x SourceLayout, y frame index, z session seed, w 1 = neutral grain

    public init(rowR: SIMD4<Float>, rowG: SIMD4<Float>, rowB: SIMD4<Float>, sourceInfo: SIMD4<Float>,
                chromaInfo: SIMD4<Float>, deband: SIMD4<Float>, debandFlat: SIMD4<Float>, debandGuard: SIMD4<Float>,
                layout: SIMD4<UInt32>) {
        self.rowR = rowR
        self.rowG = rowG
        self.rowB = rowB
        self.sourceInfo = sourceInfo
        self.chromaInfo = chromaInfo
        self.deband = deband
        self.debandFlat = debandFlat
        self.debandGuard = debandGuard
        self.layout = layout
    }

    // 10 bit codes are 4x finer than the 8 bit ones the presets are authored in, so the same limits would
    // smear real 1-2 code gradients. quarter them (and halve the grain) for real 10 bit sources
    public static let tenBitThresholdScale = 0.25
    public static let tenBitGrainScale = 0.5

    // summary pyramid block sizes the shader + renderer agree on
    public static let debandBlock = 8
    public static let debandCoarseBlock = 32

    public static func debandLevelSize(width: Int, height: Int, block: Int) -> (width: Int, height: Int) {
        (max((width + block - 1) / block, 1), max((height + block - 1) / block, 1))
    }

    // one 8 bit code value in the format's normalized texel units (same step for 8 bit + 16 bit containers)
    public static func codeScale(bitDepth: Int, containerBits: Int) -> Double {
        containerBits == 16
            ? 65535.0 / pow(2, Double(16 - bitDepth)) * (255.0 / (pow(2, Double(bitDepth)) - 1))
            : 255.0
    }

    public struct DebandVectors: Sendable, Equatable {
        public var deband: SIMD4<Float>
        public var flat: SIMD4<Float>
        public var guardLimits: SIMD4<Float>

        public static let off = DebandVectors(deband: .zero, flat: .zero, guardLimits: .zero)
    }

    // deband presets are in 8 bit code values, this converts them into the format's normalized texel units.
    // black level is where luma sits at pq / sdr black: 16 (8 bit) / 64 (10 bit) limited, 0 full range
    public static func debandVectors(_ parameters: DebandParameters, bitDepth: Int, containerBits: Int,
                                     range: QuantizationRange, isRGB: Bool = false) -> DebandVectors {
        guard parameters.isEnabled else { return .off }
        let code8 = 1 / codeScale(bitDepth: bitDepth, containerBits: containerBits)
        let tenBit = bitDepth >= 10
        let code = code8 * (tenBit ? tenBitThresholdScale : 1)
        let grain = parameters.grainCodes * code8 * (tenBit ? tenBitGrainScale : 1)
        let black = (range == .limited && !isRGB) ? 16 * code8 : 0
        return DebandVectors(
            deband: SIMD4(1, Float(parameters.shadowBoost), Float(grain), Float(code)),
            flat: SIMD4(Float(parameters.flatCodes * code), Float(parameters.flatSoftCodes * code),
                        Float(parameters.spreadCodes * code), Float(parameters.spreadSoftCodes * code)),
            guardLimits: SIMD4(Float(parameters.guardCodes * code), Float(parameters.guardSoftCodes * code),
                               Float(black), Float(black + 48 * code8))
        )
    }

    public static func make(transform: YCbCrDecodeTransform,
                            width: Int,
                            height: Int,
                            layout: SourceLayout,
                            chromaNudge: SIMD2<Float>,
                            deband: DebandParameters,
                            bitDepth: Int,
                            containerBits: Int,
                            range: QuantizationRange = .limited,
                            frameIndex: UInt32,
                            seed: UInt32) -> DecodeUniforms {
        let w = Float(max(width, 1))
        let h = Float(max(height, 1))
        let vectors = debandVectors(deband, bitDepth: bitDepth, containerBits: containerBits, range: range, isRGB: layout == .rgb)
        return DecodeUniforms(
            rowR: transform.rowR,
            rowG: transform.rowG,
            rowB: transform.rowB,
            sourceInfo: SIMD4(w, h, 1 / w, 1 / h),
            chromaInfo: SIMD4(chromaNudge.x, chromaNudge.y, 0, 0),
            deband: vectors.deband,
            debandFlat: vectors.flat,
            debandGuard: vectors.guardLimits,
            // rgb sources get the same grain on every channel (pure luma noise, no colour speckle)
            layout: SIMD4(layout.rawValue, frameIndex, seed, layout == .rgb ? 1 : 0)
        )
    }

    public var isDebandEnabled: Bool { deband.x > 0 }
}

// MARK: - pass 2: present

public struct PresentUniforms: Sendable, Equatable {
    public var sourceSize: SIMD4<Float>   // xy intermediate size, zw 1 / size
    public var luminance: SIMD4<Float>    // x paper white, y target peak, z effective source peak, w hlg display peak
    public var params: SIMD4<Float>       // x sharpness, y sdr highlight boost, z split position, w sdr gamma
    public var viewport: SIMD4<Float>     // xy viewport px, z scale (output / source)
    public var modes: SIMD4<UInt32>       // x transfer, y primaries 2020, z PresentOutput, w tone curve
    public var flags: SIMD4<UInt32>       // x ScalingMode, y false color, z split compare, w frame index
    // the standby <-> live liquid portal (LiquidPortalTrack), all zero at rest = the exact plain present path
    public var portal: SIMD4<Float>       // x iris (0..1, 0 or 1 = off), y t (0..600 s), z backing scale (> 0), w live dim (0..1)
    public var portalGeom: SIMD4<Float>   // xy window size (pt), zw emblem centre (pt, window space)

    public init(sourceSize: SIMD4<Float>, luminance: SIMD4<Float>, params: SIMD4<Float>, viewport: SIMD4<Float>,
                modes: SIMD4<UInt32>, flags: SIMD4<UInt32>,
                portal: SIMD4<Float> = .zero, portalGeom: SIMD4<Float> = .zero) {
        self.sourceSize = sourceSize
        self.luminance = luminance
        self.params = params
        self.viewport = viewport
        self.modes = modes
        self.flags = flags
        self.portal = portal
        self.portalGeom = portalGeom
    }

    // one frame of the portal on the live picture. inactive (at rest / reduce motion / no geometry yet) or a
    // snapshot output -> both vectors zero, which the shader treats as off
    public mutating func setPortal(_ sample: PortalFrameSample, track: LiquidPortalTrack, backingScale: Double) {
        guard sample.isActive, track.windowWidth > 1, track.windowHeight > 1, backingScale > 0,
              backingScale.isFinite, modes.z < PresentOutput.snapshotPQ.rawValue else {
            portal = .zero
            portalGeom = .zero
            return
        }
        portal = SIMD4(Float(sample.iris), Float(sample.t), Float(backingScale), Float(sample.dim))
        portalGeom = SIMD4(Float(track.windowWidth), Float(track.windowHeight), Float(track.emblemX), Float(track.emblemY))
    }

    public static func curveCode(_ curve: ToneMappingCurve) -> UInt32 {
        switch curve {
        case .bt2390: 0
        case .hardClip: 1
        case .passthrough: 2
        }
    }

    // sourcePeakNits is the *effective* peak for the transfer (EDR.effectiveSourcePeakNits)
    public static func make(sourceWidth: Int,
                            sourceHeight: Int,
                            viewportWidth: Double,
                            viewportHeight: Double,
                            transfer: ContentTransfer,
                            primaries2020: Bool,
                            output: PresentOutput,
                            settings: RenderSettings,
                            targetPeakNits: Double,
                            sourcePeakNits: Double,
                            frameIndex: UInt32,
                            portal: SIMD4<Float> = .zero,
                            portalGeom: SIMD4<Float> = .zero) -> PresentUniforms {
        let w = Float(max(sourceWidth, 1))
        let h = Float(max(sourceHeight, 1))
        let scale = viewportWidth / Double(max(sourceWidth, 1))
        let snapshot = output.isSnapshot
        // snapshots are 1:1 + clean: no sharpening, no overlays
        let scaling: ScalingMode = snapshot ? .bilinear : .resolve(filter: settings.scalingFilter, scale: scale)
        return PresentUniforms(
            sourceSize: SIMD4(w, h, 1 / w, 1 / h),
            luminance: SIMD4(Float(settings.paperWhiteNits), Float(targetPeakNits), Float(sourcePeakNits),
                             Float(EDR.hlgDisplayPeakNits(targetPeakNits: targetPeakNits))),
            params: SIMD4(snapshot ? 0 : Float(settings.sharpness), Float(settings.sdrHighlightBoost),
                          Float(settings.splitPosition), Float(SDRTransfer.gamma)),
            viewport: SIMD4(Float(viewportWidth), Float(viewportHeight), Float(scale), 0),
            modes: SIMD4(transfer.rawValue, primaries2020 ? 1 : 0, output.rawValue, curveCode(settings.toneMappingCurve)),
            flags: SIMD4(scaling.rawValue,
                         !snapshot && settings.falseColorHeatmap ? 1 : 0,
                         !snapshot && settings.splitCompare ? 1 : 0,
                         frameIndex),
            portal: snapshot ? .zero : portal,
            portalGeom: snapshot ? .zero : portalGeom
        )
    }
}
