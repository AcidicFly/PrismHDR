import Foundation
import Observation

// every user pref in one value type. it's a plain Sendable struct on purpose: the main actor owns the
// observable store, and the render actor just gets a fresh copy whenever something changes

// MARK: - option enums

public enum HDRMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case forceHDR10
    case forceHLG
    case forceSDR

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .forceHDR10: "HDR10"
        case .forceHLG: "HLG"
        case .forceSDR: "SDR"
        }
    }
}

public enum OutputPipeline: String, Codable, Sendable, CaseIterable, Identifiable {
    case extendedLinearEDR
    case nativePQ

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .extendedLinearEDR: "Extended Linear EDR"
        case .nativePQ: "Native PQ"
        }
    }

    public var shortLabel: String {
        switch self {
        case .extendedLinearEDR: "Linear EDR"
        case .nativePQ: "PQ"
        }
    }
}

public enum ToneMappingCurve: String, Codable, Sendable, CaseIterable, Identifiable {
    case bt2390
    case hardClip
    case passthrough

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bt2390: "BT.2390"
        case .hardClip: "Clip"
        case .passthrough: "Direct"
        }
    }
}

// mip guided shadow aware deband. a 1/8 + 1/32 summary of the frame says where the picture is one flat
// quantization band (8x8 range <= ~1 code, 32x32 drift small), and only there each pixel blends toward a
// smooth bilinear guide. anything w/ real contrast (2-3 code texture, edges, hud text) is left bit exact.
// every limit is in 8 bit code values, scaled down for 10 bit sources
public struct DebandParameters: Sendable, Equatable {
    // 8x8 block range that still counts as one flat band, fully rejected at flatSoftCodes. kept < 2 codes
    // on purpose: a 2 code wiggle inside 8x8 px is texture, never a quantization step
    public var flatCodes: Double
    public var flatSoftCodes: Double
    // how far the 8x8 means inside a 32x32 block may drift (a gentle gradient) + still be smoothed as one
    public var spreadCodes: Double
    public var spreadSoftCodes: Double
    // a pixel further than this from its guide is real detail and keeps its value
    public var guardCodes: Double
    public var guardSoftCodes: Double
    // extra spread + guard allowance at pq black (y 16), fading out by y 64 where 8 bit pq steps are widest
    public var shadowBoost: Double
    // zero mean temporal ign dither, faded to nothing at true black
    public var grainCodes: Double

    public init(flatCodes: Double, flatSoftCodes: Double, spreadCodes: Double, spreadSoftCodes: Double,
                guardCodes: Double, guardSoftCodes: Double, shadowBoost: Double, grainCodes: Double) {
        self.flatCodes = flatCodes
        self.flatSoftCodes = flatSoftCodes
        self.spreadCodes = spreadCodes
        self.spreadSoftCodes = spreadSoftCodes
        self.guardCodes = guardCodes
        self.guardSoftCodes = guardSoftCodes
        self.shadowBoost = shadowBoost
        self.grainCodes = grainCodes
    }

    public var isEnabled: Bool { flatCodes > 0 }

    public static let off = DebandParameters(flatCodes: 0, flatSoftCodes: 0, spreadCodes: 0, spreadSoftCodes: 0,
                                             guardCodes: 0, guardSoftCodes: 0, shadowBoost: 0, grainCodes: 0)
}

public enum DebandStrength: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case subtle
    case medium
    case strong

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: "Off"
        case .subtle: "Subtle"
        case .medium: "Medium"
        case .strong: "Strong"
        }
    }

    // the flat limit sits at ~1 code for every preset (8 bit bands are exactly 1 code apart), stronger
    // presets mostly let wider gradients + darker shadows through and add a touch more grain
    public var parameters: DebandParameters {
        switch self {
        case .off: .off
        case .subtle: DebandParameters(flatCodes: 1.0, flatSoftCodes: 1.6, spreadCodes: 2.0, spreadSoftCodes: 3.0,
                                       guardCodes: 0.6, guardSoftCodes: 1.1, shadowBoost: 0.35, grainCodes: 0.16)
        case .medium: DebandParameters(flatCodes: 1.1, flatSoftCodes: 1.75, spreadCodes: 2.5, spreadSoftCodes: 3.5,
                                       guardCodes: 0.7, guardSoftCodes: 1.25, shadowBoost: 0.5, grainCodes: 0.24)
        case .strong: DebandParameters(flatCodes: 1.2, flatSoftCodes: 1.9, spreadCodes: 3.0, spreadSoftCodes: 4.25,
                                       guardCodes: 0.8, guardSoftCodes: 1.4, shadowBoost: 0.65, grainCodes: 0.34)
        }
    }
}

public enum ColorRangeSetting: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case limited
    case full

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .limited: "Limited"
        case .full: "Full"
        }
    }
}

public enum YCbCrMatrixSetting: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case bt2020
    case bt709

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .bt2020: "BT.2020"
        case .bt709: "BT.709"
        }
    }
}

public enum ScalingFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    case catmullRom
    case bilinear
    case nearest

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .catmullRom: "Catmull-Rom"
        case .bilinear: "Bilinear"
        case .nearest: "Nearest"
        }
    }
}

public enum SnapshotFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case pqPNG16
    case linearTIFF16

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .pqPNG16: "16-bit PQ PNG"
        case .linearTIFF16: "Half-float TIFF"
        }
    }
}

// MARK: - the settings value

public struct RenderSettings: Codable, Sendable, Equatable {
    public var hdrMode: HDRMode = .auto
    public var outputPipeline: OutputPipeline = .extendedLinearEDR
    public var paperWhiteNits: Double = 203
    public var autoHeadroom: Bool = true
    // only used w/ autoHeadroom off. 1x can't clip on any screen, and flipping auto off seeds it from the
    // live screen anyway (seedHeadroomOverride) so nobody starts out mapping into headroom they don't have
    public var peakHeadroomOverride: Double = 1
    public var toneMappingCurve: ToneMappingCurve = .bt2390
    public var debandStrength: DebandStrength = .subtle
    public var colorRange: ColorRangeSetting = .auto
    public var ycbcrMatrix: YCbCrMatrixSetting = .auto
    public var scalingFilter: ScalingFilter = .catmullRom
    public var sharpness: Double = 0
    public var sdrHighlightBoost: Double = 0
    public var splitCompare: Bool = false
    public var splitPosition: Double = 0.5
    public var falseColorHeatmap: Bool = false
    // off by default: window tiling / fill / zoom need the window to take any size. when on it only
    // constrains live drag resizes (the video is letterboxed inside the canvas either way)
    public var aspectLock: Bool = false
    public var alwaysOnTop: Bool = false
    public var restoreTonemapOnQuit: Bool = true
    public var autoDisableCardTonemap: Bool = true
    public var snapshotFormat: SnapshotFormat = .pqPNG16
    public var audioVolume: Double = 0.85
    public var audioMuted: Bool = false
    public var captureFormatID: String? = nil
    public var preferredDeviceID: String? = nil
    // auto never picks mjpeg unless this is on (it's 8 bit + jpeg blocks, only worth it for full res + rate)
    public var allowCompressedAuto: Bool = false
    // bumped whenever a default changes in a way saved prefs need migrating for (see migrate(from:))
    public var settingsVersion: Int = RenderSettings.currentVersion

    // v1: aspectLock default flipped to false + one time reset (the old 16:9 lock blocked tiling / fill)
    public static let currentVersion = 1

    public static let paperWhiteRange: ClosedRange<Double> = 80...400
    public static let headroomRange: ClosedRange<Double> = 1...16

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case hdrMode, outputPipeline, paperWhiteNits, autoHeadroom, peakHeadroomOverride, toneMappingCurve
        case debandStrength, colorRange, ycbcrMatrix, scalingFilter, sharpness, sdrHighlightBoost
        case splitCompare, splitPosition, falseColorHeatmap, aspectLock, alwaysOnTop
        case restoreTonemapOnQuit, autoDisableCardTonemap, snapshotFormat, audioVolume, audioMuted
        case captureFormatID, preferredDeviceID, allowCompressedAuto, settingsVersion
    }

    // every key is optional on decode so adding prefs later never nukes someone's saved setup
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RenderSettings()
        hdrMode = (try? c.decodeIfPresent(HDRMode.self, forKey: .hdrMode)) ?? d.hdrMode
        outputPipeline = (try? c.decodeIfPresent(OutputPipeline.self, forKey: .outputPipeline)) ?? d.outputPipeline
        paperWhiteNits = (try? c.decodeIfPresent(Double.self, forKey: .paperWhiteNits)) ?? d.paperWhiteNits
        autoHeadroom = (try? c.decodeIfPresent(Bool.self, forKey: .autoHeadroom)) ?? d.autoHeadroom
        peakHeadroomOverride = (try? c.decodeIfPresent(Double.self, forKey: .peakHeadroomOverride)) ?? d.peakHeadroomOverride
        toneMappingCurve = (try? c.decodeIfPresent(ToneMappingCurve.self, forKey: .toneMappingCurve)) ?? d.toneMappingCurve
        debandStrength = (try? c.decodeIfPresent(DebandStrength.self, forKey: .debandStrength)) ?? d.debandStrength
        colorRange = (try? c.decodeIfPresent(ColorRangeSetting.self, forKey: .colorRange)) ?? d.colorRange
        ycbcrMatrix = (try? c.decodeIfPresent(YCbCrMatrixSetting.self, forKey: .ycbcrMatrix)) ?? d.ycbcrMatrix
        scalingFilter = (try? c.decodeIfPresent(ScalingFilter.self, forKey: .scalingFilter)) ?? d.scalingFilter
        sharpness = (try? c.decodeIfPresent(Double.self, forKey: .sharpness)) ?? d.sharpness
        sdrHighlightBoost = (try? c.decodeIfPresent(Double.self, forKey: .sdrHighlightBoost)) ?? d.sdrHighlightBoost
        splitCompare = (try? c.decodeIfPresent(Bool.self, forKey: .splitCompare)) ?? d.splitCompare
        splitPosition = (try? c.decodeIfPresent(Double.self, forKey: .splitPosition)) ?? d.splitPosition
        falseColorHeatmap = (try? c.decodeIfPresent(Bool.self, forKey: .falseColorHeatmap)) ?? d.falseColorHeatmap
        aspectLock = (try? c.decodeIfPresent(Bool.self, forKey: .aspectLock)) ?? d.aspectLock
        alwaysOnTop = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop)) ?? d.alwaysOnTop
        restoreTonemapOnQuit = (try? c.decodeIfPresent(Bool.self, forKey: .restoreTonemapOnQuit)) ?? d.restoreTonemapOnQuit
        autoDisableCardTonemap = (try? c.decodeIfPresent(Bool.self, forKey: .autoDisableCardTonemap)) ?? d.autoDisableCardTonemap
        snapshotFormat = (try? c.decodeIfPresent(SnapshotFormat.self, forKey: .snapshotFormat)) ?? d.snapshotFormat
        audioVolume = (try? c.decodeIfPresent(Double.self, forKey: .audioVolume)) ?? d.audioVolume
        audioMuted = (try? c.decodeIfPresent(Bool.self, forKey: .audioMuted)) ?? d.audioMuted
        captureFormatID = (try? c.decodeIfPresent(String.self, forKey: .captureFormatID)) ?? d.captureFormatID
        preferredDeviceID = (try? c.decodeIfPresent(String.self, forKey: .preferredDeviceID)) ?? d.preferredDeviceID
        allowCompressedAuto = (try? c.decodeIfPresent(Bool.self, forKey: .allowCompressedAuto)) ?? d.allowCompressedAuto
        // no version key == saved before versioning existed (v0)
        let stored = (try? c.decodeIfPresent(Int.self, forKey: .settingsVersion)) ?? 0
        migrate(from: stored)
        sanitize()
    }

    // one time fixups for prefs saved by older builds, everything else the user set is kept as is
    public mutating func migrate(from version: Int) {
        if version < 1 {
            // the old default (true) forced a 16:9 contentAspectRatio that left gaps when tiling / filling
            aspectLock = false
        }
        settingsVersion = max(version, Self.currentVersion)
    }

    // the version a saved blob was written with (0 == pre versioning), nil when it isn't settings json
    public static func storedVersion(in data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["settingsVersion"] as? NSNumber)?.intValue ?? 0
    }

    // called when auto headroom gets switched off: start the manual slider where the screen is right now
    public mutating func seedHeadroomOverride(fromCurrentHeadroom headroom: Double) {
        let value = headroom.isFinite ? headroom : 1
        peakHeadroomOverride = min(max(value, Self.headroomRange.lowerBound), Self.headroomRange.upperBound)
    }

    // clamp anything a hand edited defaults plist could break
    public mutating func sanitize() {
        paperWhiteNits = min(max(paperWhiteNits.isFinite ? paperWhiteNits : 203, Self.paperWhiteRange.lowerBound), Self.paperWhiteRange.upperBound)
        peakHeadroomOverride = min(max(peakHeadroomOverride.isFinite ? peakHeadroomOverride : 1, Self.headroomRange.lowerBound), Self.headroomRange.upperBound)
        sharpness = min(max(sharpness.isFinite ? sharpness : 0, 0), 1)
        sdrHighlightBoost = min(max(sdrHighlightBoost.isFinite ? sdrHighlightBoost : 0, 0), 1)
        splitPosition = min(max(splitPosition.isFinite ? splitPosition : 0.5, 0.02), 0.98)
        audioVolume = min(max(audioVolume.isFinite ? audioVolume : 0.85, 0), 1)
    }
}

// MARK: - persisted observable store

@MainActor
@Observable
public final class SettingsStore {
    public static let defaultsKey = "PrismHDR.RenderSettings.v1"

    public var settings: RenderSettings {
        didSet {
            guard settings != oldValue else { return }
            schedulePersist()
        }
    }

    // slider drags fire dozens of changes a second, so writes coalesce + flush() forces them out on quit
    public static let persistDelay: Duration = .milliseconds(250)

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var dirty = false

    public var hasPendingWrite: Bool { dirty }

    public init(defaults: UserDefaults = .standard, key: String = SettingsStore.defaultsKey) {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key), let decoded = try? JSONDecoder().decode(RenderSettings.self, from: data) {
            settings = decoded
            // prefs from an older build were just migrated on decode: write them back right away so the
            // one time fixups really only happen once
            if let version = RenderSettings.storedVersion(in: data), version < RenderSettings.currentVersion {
                dirty = true
                flush()
            }
        } else {
            settings = RenderSettings()
        }
    }

    public func resetToDefaults() {
        // keep the window / audio bits, nobody wants reset to also blast their volume
        var fresh = RenderSettings()
        fresh.audioVolume = settings.audioVolume
        fresh.audioMuted = settings.audioMuted
        fresh.alwaysOnTop = settings.alwaysOnTop
        fresh.captureFormatID = settings.captureFormatID
        fresh.preferredDeviceID = settings.preferredDeviceID
        fresh.allowCompressedAuto = settings.allowCompressedAuto
        settings = fresh
    }

    // writes whatever is pending right now (quit, tests)
    public func flush() {
        persistTask?.cancel()
        persistTask = nil
        guard dirty else { return }
        dirty = false
        var copy = settings
        copy.sanitize()
        if let data = try? JSONEncoder().encode(copy) {
            defaults.set(data, forKey: key)
        }
    }

    private func schedulePersist() {
        dirty = true
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: Self.persistDelay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
}
