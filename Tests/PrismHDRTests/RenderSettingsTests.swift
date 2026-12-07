import Foundation
import Testing
@testable import PrismHDRCore

// persisted prefs: defaults, codable round trips, tolerance to old / hand edited json

@Suite("render settings")
struct RenderSettingsTests {
    @Test("defaults match the spec")
    func defaults() {
        let s = RenderSettings()
        #expect(s.hdrMode == .auto)
        #expect(s.outputPipeline == .extendedLinearEDR)
        #expect(s.paperWhiteNits == 203)
        // manual headroom starts at sdr (1x) until it's seeded from the live screen
        #expect(s.peakHeadroomOverride == 1)
        #expect(s.toneMappingCurve == .bt2390)
        #expect(s.debandStrength == .subtle)
        #expect(s.scalingFilter == .catmullRom)
        #expect(s.restoreTonemapOnQuit)
        #expect(s.autoDisableCardTonemap)
        // free tiling by default: macos window snapping + zoom need an unconstrained window
        #expect(!s.aspectLock)
        // auto never picks mjpeg unless the user opts in
        #expect(!s.allowCompressedAuto)
        #expect(s.settingsVersion == RenderSettings.currentVersion)
        #expect(RenderSettings.currentVersion == 1)
        #expect(!s.splitCompare)
        #expect(s.captureFormatID == nil)
    }

    @Test("codable round trip keeps every field")
    func roundTrip() throws {
        var s = RenderSettings()
        s.hdrMode = .forceHLG
        s.outputPipeline = .nativePQ
        s.paperWhiteNits = 250
        s.autoHeadroom = false
        s.peakHeadroomOverride = 8
        s.toneMappingCurve = .hardClip
        s.debandStrength = .strong
        s.colorRange = .full
        s.ycbcrMatrix = .bt709
        s.scalingFilter = .bilinear
        s.sharpness = 0.4
        s.sdrHighlightBoost = 0.3
        s.splitCompare = true
        s.splitPosition = 0.3
        s.falseColorHeatmap = true
        s.aspectLock = true
        s.alwaysOnTop = true
        s.restoreTonemapOnQuit = false
        s.autoDisableCardTonemap = false
        s.snapshotFormat = .linearTIFF16
        s.audioVolume = 0.4
        s.audioMuted = true
        s.captureFormatID = "1:420v:2560x1440"
        s.preferredDeviceID = "0x1234000fd9009b"
        s.allowCompressedAuto = true

        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: data)
        #expect(decoded == s)
    }

    @Test("headroom override seeds from the live screen, clamped")
    func seedHeadroom() {
        var s = RenderSettings()
        s.seedHeadroomOverride(fromCurrentHeadroom: 4.2)
        #expect(s.peakHeadroomOverride == 4.2)
        s.seedHeadroomOverride(fromCurrentHeadroom: 0.5)
        #expect(s.peakHeadroomOverride == RenderSettings.headroomRange.lowerBound)
        s.seedHeadroomOverride(fromCurrentHeadroom: 99)
        #expect(s.peakHeadroomOverride == RenderSettings.headroomRange.upperBound)
        s.seedHeadroomOverride(fromCurrentHeadroom: .nan)
        #expect(s.peakHeadroomOverride == 1)
    }

    @Test("empty json decodes to defaults")
    func emptyJSON() throws {
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: Data("{}".utf8))
        #expect(decoded == RenderSettings())
    }

    @Test("missing keys fall back one by one")
    func partialJSON() throws {
        let json = #"{"paperWhiteNits": 300, "debandStrength": "medium"}"#
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: Data(json.utf8))
        var expected = RenderSettings()
        expected.paperWhiteNits = 300
        expected.debandStrength = .medium
        #expect(decoded == expected)
    }

    @Test("unknown enum values, wrong types + out of range numbers get repaired")
    func garbageJSON() throws {
        let json = #"""
        {"hdrMode": "dolbyVision", "paperWhiteNits": 9999, "splitPosition": -3,
         "audioVolume": 4, "sharpness": "lots", "peakHeadroomOverride": 0, "someFuturePref": true}
        """#
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: Data(json.utf8))
        #expect(decoded.hdrMode == .auto)
        #expect(decoded.paperWhiteNits == RenderSettings.paperWhiteRange.upperBound)
        #expect(decoded.splitPosition == 0.02)
        #expect(decoded.audioVolume == 1)
        #expect(decoded.sharpness == 0)
        #expect(decoded.peakHeadroomOverride == RenderSettings.headroomRange.lowerBound)
    }

    @Test("sanitize fixes non finite values")
    func sanitizeNonFinite() {
        var s = RenderSettings()
        s.paperWhiteNits = .nan
        s.peakHeadroomOverride = .infinity
        s.splitPosition = .nan
        s.audioVolume = -.infinity
        s.sanitize()
        #expect(s.paperWhiteNits == 203)
        #expect(RenderSettings.headroomRange.contains(s.peakHeadroomOverride))
        #expect(s.splitPosition == 0.5)
        #expect(s.audioVolume == 0.85)
    }

    @Test("persisted key names stay stable (renaming one would silently reset people's prefs)")
    func stableKeys() throws {
        var s = RenderSettings()
        s.captureFormatID = "x"
        s.preferredDeviceID = "y"
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s))
        let keys = Set((object as? [String: Any])?.keys.map { $0 } ?? [])
        #expect(keys == [
            "hdrMode", "outputPipeline", "paperWhiteNits", "autoHeadroom", "peakHeadroomOverride", "toneMappingCurve",
            "debandStrength", "colorRange", "ycbcrMatrix", "scalingFilter", "sharpness", "sdrHighlightBoost",
            "splitCompare", "splitPosition", "falseColorHeatmap", "aspectLock", "alwaysOnTop",
            "restoreTonemapOnQuit", "autoDisableCardTonemap", "snapshotFormat", "audioVolume", "audioMuted",
            "captureFormatID", "preferredDeviceID", "allowCompressedAuto", "settingsVersion",
        ])
    }

    @Test("deband presets get stronger in every dimension, the flat limit never reaches 2 codes")
    func debandPresets() {
        #expect(DebandStrength.off.parameters == .off)
        #expect(!DebandStrength.off.parameters.isEnabled)
        let presets = [DebandStrength.subtle, .medium, .strong].map(\.parameters)
        for (weaker, stronger) in zip(presets, presets.dropFirst()) {
            #expect(weaker.flatCodes < stronger.flatCodes)
            #expect(weaker.flatSoftCodes < stronger.flatSoftCodes)
            #expect(weaker.spreadCodes < stronger.spreadCodes)
            #expect(weaker.guardCodes < stronger.guardCodes)
            #expect(weaker.shadowBoost < stronger.shadowBoost)
            #expect(weaker.grainCodes < stronger.grainCodes)
        }
        for p in presets {
            #expect(p.isEnabled)
            // a 2 code wiggle inside 8x8 px is real texture, every preset must fully reject it
            #expect(p.flatSoftCodes < 2)
            #expect(p.flatCodes < p.flatSoftCodes && p.spreadCodes < p.spreadSoftCodes && p.guardCodes < p.guardSoftCodes)
        }
    }

    @Test("v0 prefs (pre aspect lock fix) drop the old aspect lock once, everything else survives")
    func migratesV0() throws {
        // what a pre migration build wrote: no settingsVersion key, aspectLock was the old true default
        let json = #"{"aspectLock": true, "paperWhiteNits": 260, "alwaysOnTop": true, "debandStrength": "strong", "audioVolume": 0.4}"#
        #expect(RenderSettings.storedVersion(in: Data(json.utf8)) == 0)
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: Data(json.utf8))
        #expect(!decoded.aspectLock)
        #expect(decoded.settingsVersion == RenderSettings.currentVersion)
        #expect(decoded.paperWhiteNits == 260)
        #expect(decoded.alwaysOnTop)
        #expect(decoded.debandStrength == .strong)
        #expect(decoded.audioVolume == 0.4)
    }

    @Test("v1 prefs keep an aspect lock the user turned back on")
    func keepsV1() throws {
        let json = #"{"aspectLock": true, "settingsVersion": 1}"#
        #expect(RenderSettings.storedVersion(in: Data(json.utf8)) == 1)
        let decoded = try JSONDecoder().decode(RenderSettings.self, from: Data(json.utf8))
        #expect(decoded.aspectLock)
        #expect(decoded.settingsVersion == 1)
        // and a round trip of migrated settings stays put
        let again = try JSONDecoder().decode(RenderSettings.self, from: JSONEncoder().encode(decoded))
        #expect(again.aspectLock)
        #expect(RenderSettings.storedVersion(in: Data("nope".utf8)) == nil)
    }
}

@Suite("settings store")
@MainActor
struct SettingsStoreTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "PrismHDRTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    @Test("changes persist + reload in a fresh store")
    func persists() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults, key: "settings")
        #expect(store.settings == RenderSettings())
        store.settings.paperWhiteNits = 260
        store.settings.falseColorHeatmap = true

        // writes are debounced: nothing hits defaults until the delay passes or flush() forces it
        #expect(store.hasPendingWrite)
        #expect(defaults.data(forKey: "settings") == nil)
        store.flush()
        #expect(!store.hasPendingWrite)

        let reloaded = SettingsStore(defaults: defaults, key: "settings")
        #expect(reloaded.settings.paperWhiteNits == 260)
        #expect(reloaded.settings.falseColorHeatmap)
    }

    @Test("a burst of changes coalesces into one write after the debounce")
    func debounced() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults, key: "settings")
        for step in 0..<20 {
            store.settings.paperWhiteNits = 150 + Double(step)
        }
        #expect(defaults.data(forKey: "settings") == nil)

        // generous wait (ci machines are slow), the write itself is 250 ms out
        let deadline = ContinuousClock.now + .seconds(5)
        while store.hasPendingWrite, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!store.hasPendingWrite)
        #expect(SettingsStore(defaults: defaults, key: "settings").settings.paperWhiteNits == 169)
    }

    @Test("v0 prefs are migrated + written back as v1 on first load, the migration never repeats")
    func migrationPersists() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(Data(#"{"aspectLock": true, "paperWhiteNits": 240}"#.utf8), forKey: "settings")
        let store = SettingsStore(defaults: defaults, key: "settings")
        #expect(!store.settings.aspectLock)
        #expect(store.settings.paperWhiteNits == 240)
        // already written back, no debounce wait
        let stored = try #require(defaults.data(forKey: "settings"))
        #expect(RenderSettings.storedVersion(in: stored) == RenderSettings.currentVersion)
        #expect(!store.hasPendingWrite)

        // the user turns it back on: a fresh launch keeps it
        store.settings.aspectLock = true
        store.flush()
        #expect(SettingsStore(defaults: defaults, key: "settings").settings.aspectLock)
    }

    @Test("corrupt stored data falls back to defaults")
    func corruptData() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(Data("not json".utf8), forKey: "settings")
        #expect(SettingsStore(defaults: defaults, key: "settings").settings == RenderSettings())
    }

    @Test("reset keeps audio + window + device prefs")
    func resetKeepsPersonalBits() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults, key: "settings")
        store.settings.audioVolume = 0.3
        store.settings.alwaysOnTop = true
        store.settings.captureFormatID = "0:420v:3840x2160"
        store.settings.paperWhiteNits = 120
        store.settings.debandStrength = .strong
        store.settings.allowCompressedAuto = true
        store.resetToDefaults()

        #expect(store.settings.audioVolume == 0.3)
        #expect(store.settings.alwaysOnTop)
        #expect(store.settings.captureFormatID == "0:420v:3840x2160")
        #expect(store.settings.paperWhiteNits == 203)
        #expect(store.settings.debandStrength == .subtle)
        #expect(store.settings.allowCompressedAuto)
    }
}
