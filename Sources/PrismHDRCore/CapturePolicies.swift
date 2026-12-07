import Foundation

// the pure decision bits of the live capture loop, kept out of the avfoundation / metal code so they can be
// unit tested: when an hdmi timing change is worth touching the session for, when auto mode should step
// down bc the usb link can't keep up, the honest frame counters and the display link's vrr pacing

// MARK: - retune on hdmi timing changes

extension CaptureTarget {
    // the 4k x's refresh readout wobbles (59.93 <-> 59.99 for one 59.94 signal), anything under this is the
    // same mode and must never bounce the session
    public static let refreshJitterHz = 0.15

    public func isSameMode(as other: CaptureTarget?) -> Bool {
        guard let other else { return false }
        return width == other.width && height == other.height && abs(frameRate - other.frameRate) < Self.refreshJitterHz
    }
}

public enum CaptureRetune: Sendable, Equatable {
    // nothing worth touching
    case keep
    // same format, different device rate: just update the frame durations under the held device lock
    case retime(fps: Double)
    // a different format wins: full session restart
    case restart(formatID: String)
}

public enum CaptureRetunePolicy {
    public static func decide(activeFormatID: String,
                              activeFrameRate: Double,
                              candidates: [CaptureFormatCandidate],
                              target: CaptureTarget?,
                              allowCompressed: Bool = false,
                              budget: Double = CaptureBandwidth.uncompressedBudgetBytesPerSecond) -> CaptureRetune {
        guard let best = CaptureFormatRanker.best(candidates, target: target, allowCompressed: allowCompressed, budget: budget) else {
            return .keep
        }
        if best.id != activeFormatID { return .restart(formatID: best.id) }
        let rate = CaptureFormatRanker.frameRate(for: best, target: target)
        return abs(rate - activeFrameRate) < CaptureTarget.refreshJitterHz ? .keep : .retime(fps: rate)
    }
}

// MARK: - sustained throughput guard

// auto mode's safety net: the bandwidth table is a model, the usb bus is reality. if the card keeps
// delivering < 90% of the locked rate for 3 straight seconds (after a short settle), step down once to the
// best uncompressed format that fits what the link actually carried. it fires at most once until rearm()
// (new hdmi mode, new device, user picked something), so it can never ping pong
public struct ThroughputGuard: Sendable, Equatable {
    public static let settleSeconds = 2.0
    public static let sustainSeconds = 3.0
    public static let minimumRatio = 0.9

    public enum Verdict: Sendable, Equatable {
        case fine
        // below target, not for long enough yet (or still settling)
        case watching
        // step down: the mean fps that really arrived over the starved window
        case stepDown(observedFPS: Double)
    }

    private var sessionStart: Double?
    private var belowSince: Double?
    private var belowSum = 0.0
    private var belowCount = 0
    public private(set) var hasFired = false

    public init() {}

    // a fresh capture session (any start / restart). keeps hasFired, so the guard's own step down can't
    // trigger another one
    public mutating func startSession(at now: Double) {
        sessionStart = now
        clearWindow()
    }

    public mutating func rearm() {
        hasFired = false
        clearWindow()
    }

    public mutating func observe(captureFPS: Double, targetFPS: Double, at now: Double) -> Verdict {
        guard !hasFired, let start = sessionStart, targetFPS > 1, captureFPS.isFinite else {
            clearWindow()
            return .fine
        }
        guard now - start >= Self.settleSeconds else { return .watching }
        guard captureFPS < targetFPS * Self.minimumRatio else {
            clearWindow()
            return .fine
        }
        if belowSince == nil { belowSince = now }
        belowSum += captureFPS
        belowCount += 1
        guard let since = belowSince, now - since >= Self.sustainSeconds else { return .watching }
        hasFired = true
        let observed = belowSum / Double(max(belowCount, 1))
        clearWindow()
        return .stepDown(observedFPS: observed)
    }

    private mutating func clearWindow() {
        belowSince = nil
        belowSum = 0
        belowCount = 0
    }

    // the step down target: highest ranked *uncompressed* format that fits the bandwidth the link really
    // carried (observed fps x current frame size), never the format that just starved
    public static func stepDownFormat(from active: CaptureFormatCandidate,
                                      observedFPS: Double,
                                      candidates: [CaptureFormatCandidate],
                                      target: CaptureTarget?) -> (format: CaptureFormatCandidate, budget: Double)? {
        guard let observedBytes = CaptureBandwidth.bytesPerSecond(active, fps: observedFPS), observedBytes > 0 else { return nil }
        let pool = candidates.filter { !$0.isCompressedSource && $0.id != active.id }
        guard let pick = CaptureFormatRanker.best(pool, target: target, allowCompressed: false, budget: observedBytes) else { return nil }
        // only worth giving up resolution if the pick really delivers more frames than what arrives now
        let pickRate = CaptureFormatRanker.deliverableFrameRate(for: pick, target: target, budget: observedBytes)
        guard pickRate >= observedFPS + 1 else { return nil }
        return (pick, observedBytes)
    }
}

// MARK: - honest frame telemetry

// raw monotonic counters straight off the pipeline
public struct PipelineCounters: Sendable, Equatable {
    // unique frames the card handed us
    public var capturedFrames = 0
    // frames that really reached the glass
    public var presentedFrames = 0
    // avfoundation's own didDrop: the card / driver lost it before we ever saw it
    public var captureDrops = 0
    // a newer frame replaced an older one in the mailbox before vsync (source outruns the display)
    public var supersededFrames = 0
    // vsyncs skipped bc the gpu was still busy + drawables the compositor threw away
    public var skippedPresents = 0

    public init(capturedFrames: Int = 0, presentedFrames: Int = 0, captureDrops: Int = 0,
                supersededFrames: Int = 0, skippedPresents: Int = 0) {
        self.capturedFrames = capturedFrames
        self.presentedFrames = presentedFrames
        self.captureDrops = captureDrops
        self.supersededFrames = supersededFrames
        self.skippedPresents = skippedPresents
    }
}

public struct FrameTelemetry: Sendable, Equatable {
    public var captureFPS = 0.0
    public var renderFPS = 0.0
    // since the current capture session started (start / format switch / reconnect)
    public var captureDrops = 0
    public var rendererSkips = 0
    public var supersededFrames = 0
    public var skippedPresents = 0

    public init() {}
}

// turns the cumulative counters into per second rates + per session totals. capture drops + renderer skips
// are never lumped together, and both restart from zero whenever the session id changes
public struct FrameTelemetryTracker: Sendable {
    private var sessionID: Int?
    private var baseline = PipelineCounters()
    private var last: PipelineCounters?

    public init() {}

    public mutating func update(_ counters: PipelineCounters, elapsedSeconds: Double, sessionID: Int) -> FrameTelemetry {
        if sessionID != self.sessionID {
            self.sessionID = sessionID
            baseline = counters
        }
        let previous = last ?? counters
        last = counters
        let elapsed = max(elapsedSeconds, 0.001)
        var telemetry = FrameTelemetry()
        telemetry.captureFPS = Double(max(counters.capturedFrames - previous.capturedFrames, 0)) / elapsed
        telemetry.renderFPS = Double(max(counters.presentedFrames - previous.presentedFrames, 0)) / elapsed
        telemetry.captureDrops = max(counters.captureDrops - baseline.captureDrops, 0)
        telemetry.supersededFrames = max(counters.supersededFrames - baseline.supersededFrames, 0)
        telemetry.skippedPresents = max(counters.skippedPresents - baseline.skippedPresents, 0)
        telemetry.rendererSkips = telemetry.supersededFrames + telemetry.skippedPresents
        return telemetry
    }
}

// MARK: - display link vrr pacing

// asks the display link to tick at the capture rate (or a clean multiple of it) inside the screen's
// supported range, so a 48-144 hz vrr panel locks to 59.94 / 120 instead of 2-3 pulling down a 59.94
// source onto a fixed 144 hz cadence
public enum DisplayPacing {
    public struct FrameRateRange: Sendable, Equatable {
        public var minimum: Double
        public var maximum: Double
        public var preferred: Double

        public init(minimum: Double, maximum: Double, preferred: Double) {
            self.minimum = minimum
            self.maximum = maximum
            self.preferred = preferred
        }
    }

    public static func frameRateRange(captureFPS: Double?, displayMinFPS: Double, displayMaxFPS: Double) -> FrameRateRange {
        let maxFPS = displayMaxFPS.isFinite && displayMaxFPS > 1 ? displayMaxFPS : 60
        let minFPS = displayMinFPS.isFinite && displayMinFPS > 1 ? min(displayMinFPS, maxFPS) : maxFPS
        guard let fps = captureFPS, fps.isFinite, fps > 1 else {
            return FrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
        }
        var preferred = fps
        // slower than the panel can go (30 fps on a 48 hz floor): the smallest whole multiple that fits
        if preferred < minFPS {
            preferred *= (minFPS / fps).rounded(.up)
        }
        preferred = min(max(preferred, minFPS), maxFPS)
        return FrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: preferred)
    }
}

// MARK: - idle sleep prevention

// playing a console thru a capture card looks like zero mouse / keyboard activity to macos, so we hold
// display + system sleep assertions while live video is actually on screen. console asleep (no hdmi
// signal), frame frozen, window hidden / minimized / occluded on another space or quitting all drop it
public enum SleepPreventionPolicy {
    public static func shouldPreventSleep(isRunning: Bool,
                                          framesFlowing: Bool,
                                          hasLiveSignal: Bool,
                                          isFrozen: Bool,
                                          isWindowVisible: Bool,
                                          isTerminating: Bool) -> Bool {
        isRunning && framesFlowing && hasLiveSignal && !isFrozen && isWindowVisible && !isTerminating
    }
}
