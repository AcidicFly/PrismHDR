import Testing
@testable import PrismHDRCore

// the format list the elgato 4k x actually exposes through avfoundation on macos 26:
//   nv12 '420v' uncompressed: 2160p <= 60, 1440p <= 144, 1080p <= 240
//   mjpeg (420v decompressed from 'dmb1'): 2160p <= 144, 3440x1440 <= 144
//   yuy2 'yuvs' 4:2:2: 2160p <= 50, 1440p <= 60, 1080p <= 144
// the per-format frame rate lists are filled in w/ the usual ladder, only the max matters for ranking
enum ElgatoFormats {
    static let nv12_2160 = CaptureFormatCandidate(formatIndex: 0, width: 3840, height: 2160, frameRates: [60, 50, 30, 25, 24], pixelFormat: FourCC.nv12VideoRange)
    static let nv12_uw1440 = CaptureFormatCandidate(formatIndex: 10, width: 3440, height: 1440, frameRates: [60, 59.94], pixelFormat: FourCC.nv12VideoRange)
    static let nv12_1440 = CaptureFormatCandidate(formatIndex: 1, width: 2560, height: 1440, frameRates: [144, 120, 60, 50, 30], pixelFormat: FourCC.nv12VideoRange)
    static let nv12_uw1080 = CaptureFormatCandidate(formatIndex: 11, width: 2560, height: 1080, frameRates: [144, 120, 60, 59.94], pixelFormat: FourCC.nv12VideoRange)
    static let nv12_1080 = CaptureFormatCandidate(formatIndex: 2, width: 1920, height: 1080, frameRates: [240, 144, 120, 60, 50, 30], pixelFormat: FourCC.nv12VideoRange)
    static let mjpeg_2160 = CaptureFormatCandidate(formatIndex: 3, width: 3840, height: 2160, frameRates: [144, 120, 60, 30], pixelFormat: FourCC.nv12VideoRange, decompressedFrom: FourCC.mjpegDMB1)
    static let mjpeg_uw1440 = CaptureFormatCandidate(formatIndex: 4, width: 3440, height: 1440, frameRates: [144, 120, 60], pixelFormat: FourCC.nv12VideoRange, decompressedFrom: FourCC.mjpegDMB1)
    static let yuy2_2160 = CaptureFormatCandidate(formatIndex: 5, width: 3840, height: 2160, frameRates: [50, 30, 25, 24], pixelFormat: FourCC.yuvs)
    static let yuy2_1440 = CaptureFormatCandidate(formatIndex: 6, width: 2560, height: 1440, frameRates: [60, 50, 30], pixelFormat: FourCC.yuvs)
    static let yuy2_1080 = CaptureFormatCandidate(formatIndex: 7, width: 1920, height: 1080, frameRates: [144, 120, 60, 30], pixelFormat: FourCC.yuvs)

    static let all = [mjpeg_2160, yuy2_2160, nv12_1080, mjpeg_uw1440, nv12_uw1440, nv12_uw1080, nv12_2160, yuy2_1440, nv12_1440, yuy2_1080]

    // hypothetical future firmware / other card w/ a real 10 bit mode
    static let p010_2160 = CaptureFormatCandidate(formatIndex: 8, width: 3840, height: 2160, frameRates: [60, 30], pixelFormat: FourCC.p010VideoRange)
    static let p010_1080 = CaptureFormatCandidate(formatIndex: 9, width: 1920, height: 1080, frameRates: [60, 30], pixelFormat: FourCC.p010VideoRange)
}

@Suite("capture format ranking")
struct CaptureFormatRankingTests {
    // the macos uvc wall (~460 MB/s) means 4k60 nv12 (746 MB/s) only ever delivers ~37 fps, so auto ranks on
    // the frames that really arrive: 1440p60 nv12 (331 MB/s) is a clean, uncompressed 60
    @Test("no live timing yet: auto picks uncompressed 1440p60 nv12, not bandwidth starved 4k60")
    func autoWithoutSignal() {
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: nil) == ElgatoFormats.nv12_1440)
    }

    @Test("ps5 at 2160p59.94 -> uncompressed 1440p60 nv12 over starved 4k60 nv12 + compressed 4k60 mjpeg")
    func liveSignal() throws {
        let target = CaptureTarget(width: 3840, height: 2160, frameRate: 59.93)
        let ranked = CaptureFormatRanker.rank(ElgatoFormats.all, target: target)
        let best = try #require(ranked.first)
        #expect(best == ElgatoFormats.nv12_1440)
        #expect(!best.isCompressed)
        #expect(CaptureFormatRanker.frameRate(for: best, target: target) == 60)
        #expect(CaptureFormatRanker.deliverableFrameRate(for: best, target: target) == 60)
        // 4k60 nv12 is still the next best uncompressed option, mjpeg sinks to the bottom
        let starved = try #require(ranked.firstIndex(of: ElgatoFormats.nv12_2160))
        let mjpeg = try #require(ranked.firstIndex(of: ElgatoFormats.mjpeg_2160))
        #expect(starved < mjpeg)
        #expect(ranked.suffix(2).allSatisfy { $0.isCompressed })
        #expect(CaptureFormatRanker.deliverableFrameRate(for: ElgatoFormats.nv12_2160, target: target) < 37.5)
    }

    @Test("allowCompressedAuto lets 4k60 mjpeg win a 4k60 source, uncompressed still wins where it delivers")
    func allowCompressed() {
        let fourK = CaptureTarget(width: 3840, height: 2160, frameRate: 59.94)
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: fourK, allowCompressed: true) == ElgatoFormats.mjpeg_2160)
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: fourK, allowCompressed: false) == ElgatoFormats.nv12_1440)
        // a source uncompressed can carry in full never goes mjpeg, even when it's allowed
        for target in [CaptureTarget(width: 1920, height: 1080, frameRate: 120), CaptureTarget(width: 2560, height: 1440, frameRate: 60),
                       CaptureTarget(width: 3840, height: 2160, frameRate: 30)] {
            #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: target, allowCompressed: true)?.isCompressed == false, "\(target)")
        }
    }

    @Test("a device that only offers mjpeg still gets a format")
    func mjpegOnlyDevice() {
        let only = [ElgatoFormats.mjpeg_2160, ElgatoFormats.mjpeg_uw1440]
        #expect(CaptureFormatRanker.best(only, target: CaptureTarget(width: 3840, height: 2160, frameRate: 60)) == ElgatoFormats.mjpeg_2160)
    }

    @Test("best format per source = what really arrives in full", arguments: [
        // 1440p above 80 fps doesn't fit thru the link (1440p120 nv12 measured 83 fps), 1080p does
        (CaptureTarget(width: 2560, height: 1440, frameRate: 144), ElgatoFormats.nv12_1080),
        (CaptureTarget(width: 2560, height: 1440, frameRate: 120), ElgatoFormats.nv12_1080),
        (CaptureTarget(width: 2560, height: 1440, frameRate: 60), ElgatoFormats.nv12_1440),
        (CaptureTarget(width: 1920, height: 1080, frameRate: 240), ElgatoFormats.nv12_1080),
        (CaptureTarget(width: 1920, height: 1080, frameRate: 120), ElgatoFormats.nv12_1080),
        (CaptureTarget(width: 1920, height: 1080, frameRate: 60), ElgatoFormats.nv12_1080),
        // 4k50 nv12 is 622 MB/s (~36 fps), 1440p50 is a clean 50
        (CaptureTarget(width: 3840, height: 2160, frameRate: 50), ElgatoFormats.nv12_1440),
        // 4k30 nv12 is 373 MB/s: fits, full res wins
        (CaptureTarget(width: 3840, height: 2160, frameRate: 30), ElgatoFormats.nv12_2160),
    ])
    func matchingMode(target: CaptureTarget, expected: CaptureFormatCandidate) {
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: target) == expected)
    }

    @Test("1080p120 source picks uncompressed 1080p120 nv12 at the full 120")
    func tenEightyOneTwenty() throws {
        let target = CaptureTarget(width: 1920, height: 1080, frameRate: 120)
        let best = try #require(CaptureFormatRanker.best(ElgatoFormats.all, target: target))
        #expect(best == ElgatoFormats.nv12_1080)
        #expect(CaptureFormatRanker.frameRate(for: best, target: target) == 120)
        #expect(CaptureFormatRanker.deliverableFrameRate(for: best, target: target) == 120)
    }

    @Test("4k120 source: 1080p120 nv12 (the only uncompressed 120 the link carries) beats starved 1440p / 4k + mjpeg")
    func fourKOneTwenty() {
        let target = CaptureTarget(width: 3840, height: 2160, frameRate: 120)
        let ranked = CaptureFormatRanker.rank(ElgatoFormats.all, target: target)
        #expect(ranked.first == ElgatoFormats.nv12_1080)
        let nv12 = ranked.firstIndex(of: ElgatoFormats.nv12_2160) ?? .max
        let mjpeg = ranked.firstIndex(of: ElgatoFormats.mjpeg_2160) ?? .max
        #expect(nv12 < mjpeg)
    }

    @Test("ultrawide 3440x1440 source picks matching ultrawide uncompressed, 16:9 ps5 never picks ultrawide")
    func ultrawide() {
        let uw60 = CaptureTarget(width: 3440, height: 1440, frameRate: 60)
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: uw60) == ElgatoFormats.nv12_uw1440)

        let uw144 = CaptureTarget(width: 3440, height: 1440, frameRate: 144)
        let best = CaptureFormatRanker.best(ElgatoFormats.all, target: uw144)
        #expect(best?.isCompressed == false)
        #expect(best == ElgatoFormats.nv12_uw1080)

        // regression: 3440x1440 nv12 has more pixels than 2560x1440 nv12 under the usb ceiling,
        // but a 16:9 ps5 must still get 16:9 2560x1440, never 21:9 ultrawide
        let ps5 = CaptureTarget(width: 3840, height: 2160, frameRate: 59.93)
        #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: ps5) == ElgatoFormats.nv12_1440)
    }

    @Test("mjpeg never wins by default + every mjpeg mode ranks below every uncompressed one")
    func mjpegNeverPreferred() {
        let target = CaptureTarget(width: 3840, height: 2160, frameRate: 60)
        let ranked = CaptureFormatRanker.rank(ElgatoFormats.all, target: target)
        #expect(ranked.first?.isCompressedSource == false)
        let firstCompressed = ranked.firstIndex(where: \.isCompressed) ?? .max
        let lastUncompressed = ranked.lastIndex(where: { !$0.isCompressed }) ?? 0
        #expect(lastUncompressed < firstCompressed)
        let fourK = ranked.filter { $0.width == 3840 }
        #expect(fourK.last == ElgatoFormats.mjpeg_2160)
        #expect(fourK.first == ElgatoFormats.nv12_2160)
    }

    @Test("nothing in the 4k x list is ever beaten by mjpeg at the same size + rate coverage")
    func uncompressedFirstEverywhere() {
        let targets = [
            CaptureTarget(width: 3840, height: 2160, frameRate: 60),
            CaptureTarget(width: 2560, height: 1440, frameRate: 144),
            CaptureTarget(width: 1920, height: 1080, frameRate: 120),
            CaptureTarget(width: 1280, height: 720, frameRate: 60),
        ]
        for target in targets {
            #expect(CaptureFormatRanker.best(ElgatoFormats.all, target: target)?.isCompressedSource == false, "mjpeg won for \(target)")
        }
    }

    @Test("a real 10 bit mode beats every 8 bit one, as long as it fits thru the link")
    func tenBitWins() {
        let formats = ElgatoFormats.all + [ElgatoFormats.p010_2160, ElgatoFormats.p010_1080]
        #expect(CaptureFormatRanker.best(formats, target: nil) == ElgatoFormats.p010_1080)
        #expect(CaptureFormatRanker.best(formats, target: CaptureTarget(width: 3840, height: 2160, frameRate: 59.94)) == ElgatoFormats.p010_1080)
        #expect(CaptureFormatRanker.best(formats, target: CaptureTarget(width: 1920, height: 1080, frameRate: 60)) == ElgatoFormats.p010_1080)
        // 4k60 p010 is 1.5 GB/s: ~18 fps over macos uvc, a clean 8 bit 60 beats it
        let starved = ElgatoFormats.all + [ElgatoFormats.p010_2160]
        #expect(CaptureFormatRanker.best(starved, target: CaptureTarget(width: 3840, height: 2160, frameRate: 60)) == ElgatoFormats.nv12_1440)
        #expect(ElgatoFormats.p010_2160.isTenBit)
        #expect(ElgatoFormats.p010_2160.family == .tenBit)
    }

    @Test("bandwidth model reproduces the live uvc_bench numbers on this mac")
    func bandwidthModel() throws {
        let mb = 1_000_000.0
        let rate1440 = try #require(CaptureBandwidth.bytesPerSecond(ElgatoFormats.nv12_1440, fps: 59.94))
        #expect(abs(rate1440 / mb - 331) < 1)
        let rate4K = try #require(CaptureBandwidth.bytesPerSecond(ElgatoFormats.nv12_2160, fps: 60))
        #expect(abs(rate4K / mb - 746) < 1)
        let rate1080 = try #require(CaptureBandwidth.bytesPerSecond(ElgatoFormats.nv12_1080, fps: 120))
        #expect(abs(rate1080 / mb - 373) < 1)
        #expect(CaptureBandwidth.bytesPerSecond(ElgatoFormats.mjpeg_2160, fps: 60) == nil)

        // what the 460 MB/s wall predicts vs what uvc_bench measured
        let wall = CaptureBandwidth.measuredCeilingBytesPerSecond
        let cases: [(CaptureFormatCandidate, Double, Double)] = [
            (ElgatoFormats.nv12_1440, 120, 83.38),
            (ElgatoFormats.yuy2_1080, 144, 111.50),
            (ElgatoFormats.nv12_1080, 240, 147.75),
            (ElgatoFormats.nv12_2160, 30, 30.00),
            (ElgatoFormats.nv12_1440, 60, 59.88),
        ]
        for (format, asked, measured) in cases {
            let predicted = CaptureBandwidth.deliverableFrameRate(format, at: asked, budget: wall)
            #expect(abs(predicted - measured) / measured < 0.015, "\(format.label) @ \(asked): predicted \(predicted), measured \(measured)")
        }
        // the picker's "~37 fps max on Mac" note
        let ceiling = try #require(CaptureBandwidth.maxFrameRate(ElgatoFormats.nv12_2160, budget: wall))
        #expect(Int(ceiling.rounded()) == 37)
        #expect(CaptureBandwidth.isBandwidthLimited(ElgatoFormats.nv12_2160))
        #expect(!CaptureBandwidth.isBandwidthLimited(ElgatoFormats.yuy2_1440))
        #expect(!CaptureBandwidth.isBandwidthLimited(ElgatoFormats.mjpeg_2160))
        #expect(CaptureBandwidth.bytesPerPixel(FourCC.p010VideoRange) == 3)
        #expect(CaptureBandwidth.bytesPerPixel(FourCC.yuvs) == 2)
        #expect(CaptureBandwidth.bytesPerPixel(FourCC.bgra) == 4)
    }

    @Test("frame rate lock: smallest covering rate, else the fastest")
    func frameRateSelection() {
        let ntsc = CaptureFormatCandidate(formatIndex: 9, width: 3840, height: 2160, frameRates: [60, 59.94, 50, 30], pixelFormat: FourCC.nv12VideoRange)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: CaptureTarget(width: 3840, height: 2160, frameRate: 59.94)) == 59.94)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: CaptureTarget(width: 3840, height: 2160, frameRate: 59.93)) == 59.94)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: CaptureTarget(width: 3840, height: 2160, frameRate: 50)) == 50)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: CaptureTarget(width: 3840, height: 2160, frameRate: 120)) == 60)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: nil) == 60)
        #expect(CaptureFormatRanker.frameRate(for: ntsc, target: CaptureTarget(width: 3840, height: 2160, frameRate: 0)) == 60)
    }

    @Test("continuous ranges (continuity camera style) lock to the exact source rate")
    func continuousRanges() {
        let webcam = CaptureFormatCandidate(formatIndex: 0, width: 1920, height: 1080,
                                            frameRateRanges: [FrameRateRange(minFPS: 1, maxFPS: 30), FrameRateRange(minFPS: 1, maxFPS: 60)],
                                            pixelFormat: FourCC.nv12VideoRange)
        #expect(webcam.maxFrameRate == 60)
        #expect(CaptureFormatRanker.frameRate(for: webcam, target: CaptureTarget(width: 1920, height: 1080, frameRate: 59.94)) == 59.94)
        #expect(CaptureFormatRanker.frameRate(for: webcam, target: CaptureTarget(width: 1920, height: 1080, frameRate: 24)) == 24)
        // above every range: the fastest the format can do
        #expect(CaptureFormatRanker.frameRate(for: webcam, target: CaptureTarget(width: 1920, height: 1080, frameRate: 120)) == 60)
        #expect(CaptureFormatRanker.frameRate(for: webcam, target: nil) == 60)
        // a continuous 1...60 range covers a 59.94 source, so it doesn't lose rate coverage to a discrete 60
        let discrete = CaptureFormatCandidate(formatIndex: 1, width: 1920, height: 1080, frameRates: [60, 30], pixelFormat: FourCC.nv12VideoRange)
        let target = CaptureTarget(width: 1920, height: 1080, frameRate: 59.94)
        #expect(CaptureFormatRanker.score(webcam, target: target) >= CaptureFormatRanker.score(discrete, target: target) - 1)
    }

    @Test("frame rate ranges: discrete vs continuous + tolerance")
    func rangeShape() {
        #expect(!FrameRateRange.discrete(60).isContinuous)
        #expect(FrameRateRange(minFPS: 1, maxFPS: 60).isContinuous)
        #expect(FrameRateRange(minFPS: 60, maxFPS: 1) == FrameRateRange(minFPS: 1, maxFPS: 60))
        #expect(FrameRateRange.discrete(59.94).contains(59.94))
        #expect(FrameRateRange.discrete(59.94).contains(59.945))
        #expect(!FrameRateRange.discrete(59.94).contains(60))
    }

    @Test("exact rational durations, ntsc rates stay ntsc", arguments: [
        (60.0, Int64(1), Int32(60)),
        (59.94, Int64(1001), Int32(60000)),
        (29.97, Int64(1001), Int32(30000)),
        (23.976, Int64(1001), Int32(24000)),
        (119.88, Int64(1001), Int32(120000)),
        (144.0, Int64(1), Int32(144)),
        (47.5, Int64(1000), Int32(47500)),
    ])
    func durations(fps: Double, value: Int64, timescale: Int32) {
        let duration = FrameDuration.make(fps: fps)
        #expect(duration == FrameDuration(value: value, timescale: timescale))
        #expect(isClose(duration.fps, fps, tolerance: 0.001))
    }

    @Test("garbage fps falls back to a sane 60")
    func durationGarbage() {
        #expect(FrameDuration.make(fps: 0) == FrameDuration(value: 1, timescale: 60))
        #expect(FrameDuration.make(fps: .nan) == FrameDuration(value: 1, timescale: 60))
        #expect(FrameDuration.make(fps: -5) == FrameDuration(value: 1, timescale: 60))
    }

    @Test("selector: inside a continuous range is exact, ends + discrete use the range's own durations")
    func selector() {
        let continuous = [FrameRateRange(minFPS: 1, maxFPS: 60)]
        #expect(FrameRateSelector.select(fps: 59.94, ranges: continuous) == .exact(rangeIndex: 0, duration: FrameDuration(value: 1001, timescale: 60000)))
        #expect(FrameRateSelector.select(fps: 60, ranges: continuous) == .fastestEnd(rangeIndex: 0))
        #expect(FrameRateSelector.select(fps: 1, ranges: continuous) == .slowestEnd(rangeIndex: 0))

        // the 4k x: discrete only, so the closest endpoint wins
        let card = [FrameRateRange.discrete(30), .discrete(60), .discrete(50)]
        #expect(FrameRateSelector.select(fps: 59.94, ranges: card) == .fastestEnd(rangeIndex: 1))
        #expect(FrameRateSelector.select(fps: 50, ranges: card) == .fastestEnd(rangeIndex: 2))
        #expect(FrameRateSelector.select(fps: 0, ranges: card)?.rangeIndex == 1)
        #expect(FrameRateSelector.select(fps: 60, ranges: []) == nil)
    }

    @Test("labels, ids + families for the picker")
    func labels() {
        #expect(ElgatoFormats.nv12_2160.label == "4K 60 NV12 (Uncompressed)")
        #expect(ElgatoFormats.nv12_1440.label == "1440p 144 NV12 (Uncompressed)")
        #expect(ElgatoFormats.mjpeg_2160.label == "4K 144 MJPEG")
        #expect(ElgatoFormats.yuy2_2160.label == "4K 50 YUY2 4:2:2 (Uncompressed)")
        #expect(ElgatoFormats.mjpeg_2160.encodingLabel == "MJPEG")

        #expect(ElgatoFormats.nv12_2160.id == "0:420v:3840x2160")
        #expect(ElgatoFormats.mjpeg_2160.id == "3:420v:3840x2160:mjpeg")
        #expect(Set(ElgatoFormats.all.map(\.id)).count == ElgatoFormats.all.count)

        #expect(ElgatoFormats.nv12_2160.family == .uncompressed420)
        #expect(ElgatoFormats.yuy2_1080.family == .uncompressed422)
        #expect(ElgatoFormats.mjpeg_2160.family == .compressed)
        #expect(ElgatoFormats.mjpeg_2160.isCompressed && !ElgatoFormats.nv12_2160.isCompressed)
        #expect(!ElgatoFormats.mjpeg_2160.isTenBit)
        #expect(CaptureFormatCandidate(formatIndex: 0, width: 1920, height: 1080, frameRates: [60], pixelFormat: FourCC.bgra).family == .uncompressedRGB)
    }

    @Test("frame rates are kept fastest first")
    func sortedRates() {
        let candidate = CaptureFormatCandidate(formatIndex: 0, width: 1920, height: 1080, frameRates: [24, 120, 60], pixelFormat: FourCC.nv12VideoRange)
        #expect(candidate.frameRates == [120, 60, 24])
        #expect(candidate.maxFrameRate == 120)
    }

    @Test("empty list has no best format")
    func empty() {
        #expect(CaptureFormatRanker.best([], target: nil) == nil)
    }

    @Test("format selection parses bare ids and @fps caps without breaking old prefs")
    func formatSelectionRoundTrip() {
        let bare = CaptureFormatSelection.parse("17:420v:3840x2160")
        #expect(bare == CaptureFormatSelection(formatID: "17:420v:3840x2160", frameRateCap: nil))
        #expect(bare.rawID == "17:420v:3840x2160")

        let capped = CaptureFormatSelection(formatID: "17:420v:3840x2160", frameRateCap: 30)
        #expect(capped.rawID == "17:420v:3840x2160@30")
        #expect(CaptureFormatSelection.parse(capped.rawID) == capped)

        // garbage after @ falls back to the raw id
        #expect(CaptureFormatSelection.parse("17:420v:3840x2160@nope") == CaptureFormatSelection(formatID: "17:420v:3840x2160@nope"))
    }

    @Test("bandwidth-limited uncompressed formats expose their fastest safe rate (4k60 -> 29.97/30, never 4k30 yuy2)")
    func safeRateCaps() {
        let nv12_4k = CaptureFormatCandidate(formatIndex: 17, width: 3840, height: 2160,
                                             frameRates: [60, 59.94, 50, 30, 29.97], pixelFormat: FourCC.nv12VideoRange)
        let yuy2_4k = CaptureFormatCandidate(formatIndex: 18, width: 3840, height: 2160,
                                             frameRates: [50, 30, 29.97], pixelFormat: FourCC.yuvs)
        let nv12_1440 = CaptureFormatCandidate(formatIndex: 12, width: 2560, height: 1440,
                                               frameRates: [144, 120, 60, 59.94, 50, 30, 29.97], pixelFormat: FourCC.nv12VideoRange)

        // 4k60 nv12 on a 59.93 hz ps5: safe rate is 29.97 (exact 1:2, 373 MB/s)
        #expect(CaptureBandwidth.highestSafeFrameRate(for: nv12_4k, at: 59.93) == 29.97)
        // on a true 60 hz pc: safe rate is 30.0
        #expect(CaptureBandwidth.highestSafeFrameRate(for: nv12_4k, at: 60) == 30)
        // when hdmi is already 30 hz, no separate capped pick is needed
        #expect(CaptureBandwidth.highestSafeFrameRate(for: nv12_4k, at: 30) == nil)
        // 4k30 yuy2 is 497 MB/s (> 445 MB/s), so no safe cap exists
        #expect(CaptureBandwidth.highestSafeFrameRate(for: yuy2_4k, at: 50) == nil)
        // 1440p144 nv12 fits at 60 hz (no cap needed), but caps to 60 at 120 hz
        #expect(CaptureBandwidth.highestSafeFrameRate(for: nv12_1440, at: 59.94) == nil)
        #expect(CaptureBandwidth.highestSafeFrameRate(for: nv12_1440, at: 120) == 60)
        // mjpeg is never bandwidth-capped
        #expect(CaptureBandwidth.highestSafeFrameRate(for: ElgatoFormats.mjpeg_2160, at: 144) == nil)

        // capped frameRate selection matches the hdmi clock (ntsc 59.93 -> 29.97, integer 60 -> 30)
        #expect(CaptureFormatRanker.frameRate(for: nv12_4k, target: CaptureTarget(width: 3840, height: 2160, frameRate: 59.93), cap: 30) == 29.97)
        #expect(CaptureFormatRanker.frameRate(for: nv12_4k, target: CaptureTarget(width: 3840, height: 2160, frameRate: 60), cap: 30) == 30)
    }
}
