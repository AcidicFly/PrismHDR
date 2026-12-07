import Testing
@testable import PrismHDRCore

// the live capture loop's pure decisions: refresh jitter hysteresis, retune vs restart, the sustained
// throughput guard, honest drop / skip counters + display link vrr pacing

@Suite("capture retune + jitter hysteresis")
struct CaptureRetuneTests {
    @Test("the 4k x's 59.93 <-> 59.99 wobble is one mode, real changes aren't")
    func jitter() {
        let a = CaptureTarget(width: 3840, height: 2160, frameRate: 59.93)
        #expect(a.isSameMode(as: CaptureTarget(width: 3840, height: 2160, frameRate: 59.99)))
        #expect(a.isSameMode(as: CaptureTarget(width: 3840, height: 2160, frameRate: 59.94)))
        #expect(CaptureTarget(width: 3840, height: 2160, frameRate: 59.94).isSameMode(as: CaptureTarget(width: 3840, height: 2160, frameRate: 60)))
        // just past the 0.15 hz window, a different rate, a different size or no previous mode at all
        #expect(!a.isSameMode(as: CaptureTarget(width: 3840, height: 2160, frameRate: 60.10)))
        #expect(!a.isSameMode(as: CaptureTarget(width: 3840, height: 2160, frameRate: 50)))
        #expect(!a.isSameMode(as: CaptureTarget(width: 2560, height: 1440, frameRate: 59.93)))
        #expect(!a.isSameMode(as: nil))
        #expect(CaptureTarget.refreshJitterHz == 0.15)
    }

    @Test("a wobbling refresh readout never touches a running session")
    func wobbleKeeps() {
        for rate in [59.93, 59.94, 59.97, 59.99, 60.0] {
            let decision = CaptureRetunePolicy.decide(activeFormatID: ElgatoFormats.nv12_1440.id, activeFrameRate: 60,
                                                      candidates: ElgatoFormats.all,
                                                      target: CaptureTarget(width: 3840, height: 2160, frameRate: rate))
            #expect(decision == .keep, "\(rate)")
        }
    }

    @Test("rate only change on the same format retimes in place")
    func rateOnly() {
        let decision = CaptureRetunePolicy.decide(activeFormatID: ElgatoFormats.nv12_1440.id, activeFrameRate: 60,
                                                  candidates: ElgatoFormats.all,
                                                  target: CaptureTarget(width: 2560, height: 1440, frameRate: 50))
        #expect(decision == .retime(fps: 50))
    }

    @Test("a mode another format serves better restarts the session onto it")
    func restarts() {
        let decision = CaptureRetunePolicy.decide(activeFormatID: ElgatoFormats.nv12_1440.id, activeFrameRate: 60,
                                                  candidates: ElgatoFormats.all,
                                                  target: CaptureTarget(width: 1920, height: 1080, frameRate: 120))
        #expect(decision == .restart(formatID: ElgatoFormats.nv12_1080.id))
        // opting into mjpeg moves a 4k60 source over to it
        let mjpeg = CaptureRetunePolicy.decide(activeFormatID: ElgatoFormats.nv12_1440.id, activeFrameRate: 60,
                                               candidates: ElgatoFormats.all,
                                               target: CaptureTarget(width: 3840, height: 2160, frameRate: 59.94),
                                               allowCompressed: true)
        #expect(mjpeg == .restart(formatID: ElgatoFormats.mjpeg_2160.id))
    }

    @Test("no candidates means nothing to do")
    func emptyKeeps() {
        #expect(CaptureRetunePolicy.decide(activeFormatID: "x", activeFrameRate: 60, candidates: [], target: nil) == .keep)
    }
}

@Suite("sustained throughput guard")
struct ThroughputGuardTests {
    @Test("< 90% for 3 s after the settle steps down once, w/ the mean fps that arrived")
    func firesAfterSustain() {
        var guardrail = ThroughputGuard()
        guardrail.startSession(at: 0)
        // still settling, the first second of a session is always ragged
        #expect(guardrail.observe(captureFPS: 20, targetFPS: 60, at: 1) == .watching)
        #expect(guardrail.observe(captureFPS: 36, targetFPS: 60, at: 2) == .watching)
        #expect(guardrail.observe(captureFPS: 38, targetFPS: 60, at: 3) == .watching)
        #expect(guardrail.observe(captureFPS: 37, targetFPS: 60, at: 4) == .watching)
        #expect(guardrail.observe(captureFPS: 37, targetFPS: 60, at: 5) == .stepDown(observedFPS: 37))
        #expect(guardrail.hasFired)
        // fires at most once, even across the session restart it causes
        guardrail.startSession(at: 6)
        for t in 8...20 {
            #expect(guardrail.observe(captureFPS: 30, targetFPS: 60, at: Double(t)) == .fine)
        }
        // a new hdmi mode / device / manual pick rearms it
        guardrail.rearm()
        guardrail.startSession(at: 30)
        for t in 32...34 {
            #expect(guardrail.observe(captureFPS: 30, targetFPS: 60, at: Double(t)) == .watching)
        }
        #expect(guardrail.observe(captureFPS: 30, targetFPS: 60, at: 35) == .stepDown(observedFPS: 30))
    }

    @Test("a recovery inside the window resets it, >= 90% is fine")
    func recovers() {
        var guardrail = ThroughputGuard()
        guardrail.startSession(at: 0)
        #expect(guardrail.observe(captureFPS: 40, targetFPS: 60, at: 2) == .watching)
        #expect(guardrail.observe(captureFPS: 40, targetFPS: 60, at: 4) == .watching)
        #expect(guardrail.observe(captureFPS: 54, targetFPS: 60, at: 4.5) == .fine)
        #expect(guardrail.observe(captureFPS: 40, targetFPS: 60, at: 5) == .watching)
        #expect(guardrail.observe(captureFPS: 40, targetFPS: 60, at: 7.9) == .watching)
        #expect(guardrail.observe(captureFPS: 40, targetFPS: 60, at: 8) == .stepDown(observedFPS: 40))
    }

    @Test("no session / no target / garbage fps never fires")
    func ignoresNoise() {
        var guardrail = ThroughputGuard()
        #expect(guardrail.observe(captureFPS: 1, targetFPS: 60, at: 100) == .fine)
        guardrail.startSession(at: 0)
        #expect(guardrail.observe(captureFPS: 1, targetFPS: 0, at: 10) == .fine)
        #expect(guardrail.observe(captureFPS: .nan, targetFPS: 60, at: 11) == .fine)
        #expect(!guardrail.hasFired)
    }

    @Test("4k60 nv12 starving at 37 fps steps down to uncompressed 1440p60, never mjpeg")
    func stepDownTarget() throws {
        let target = CaptureTarget(width: 3840, height: 2160, frameRate: 59.94)
        let pick = try #require(ThroughputGuard.stepDownFormat(from: ElgatoFormats.nv12_2160, observedFPS: 37,
                                                               candidates: ElgatoFormats.all, target: target))
        #expect(pick.format == ElgatoFormats.nv12_1440)
        #expect(!pick.format.isCompressed)
        // the budget is what the link really carried: 3840 x 2160 x 1.5 B x 37 fps
        #expect(abs(pick.budget / 1_000_000 - 460.4) < 0.5)
    }

    @Test("no step down when nothing uncompressed delivers more frames")
    func noBetterOption() {
        let target = CaptureTarget(width: 1920, height: 1080, frameRate: 240)
        // 1080p240 nv12 tops out ~148 fps, the only other uncompressed 1080p mode (yuy2) is slower still
        #expect(ThroughputGuard.stepDownFormat(from: ElgatoFormats.nv12_1080, observedFPS: 148,
                                               candidates: [ElgatoFormats.nv12_1080, ElgatoFormats.yuy2_1080, ElgatoFormats.mjpeg_2160],
                                               target: target) == nil)
        // mjpeg as the active format has no byte size to reason about
        #expect(ThroughputGuard.stepDownFormat(from: ElgatoFormats.mjpeg_2160, observedFPS: 20,
                                               candidates: ElgatoFormats.all, target: target) == nil)
    }
}

@Suite("frame telemetry")
struct FrameTelemetryTests {
    @Test("capture drops + renderer skips are separate, per second rates come from deltas")
    func separateCounters() {
        var tracker = FrameTelemetryTracker()
        _ = tracker.update(PipelineCounters(capturedFrames: 100, presentedFrames: 100, captureDrops: 2, supersededFrames: 5, skippedPresents: 1),
                           elapsedSeconds: 1, sessionID: 1)
        let t = tracker.update(PipelineCounters(capturedFrames: 160, presentedFrames: 158, captureDrops: 5, supersededFrames: 9, skippedPresents: 2),
                               elapsedSeconds: 1, sessionID: 1)
        #expect(t.captureFPS == 60)
        #expect(t.renderFPS == 58)
        #expect(t.captureDrops == 3)
        #expect(t.supersededFrames == 4)
        #expect(t.skippedPresents == 1)
        #expect(t.rendererSkips == 5)

        let half = tracker.update(PipelineCounters(capturedFrames: 190, presentedFrames: 188, captureDrops: 5, supersededFrames: 9, skippedPresents: 2),
                                  elapsedSeconds: 0.5, sessionID: 1)
        #expect(half.captureFPS == 60)
        // per session totals keep counting up
        #expect(half.captureDrops == 3)
    }

    @Test("a new capture session (format switch / reconnect) zeroes drops + skips")
    func resetsPerSession() {
        var tracker = FrameTelemetryTracker()
        _ = tracker.update(PipelineCounters(capturedFrames: 0, presentedFrames: 0, captureDrops: 0), elapsedSeconds: 1, sessionID: 1)
        let before = tracker.update(PipelineCounters(capturedFrames: 60, presentedFrames: 60, captureDrops: 40, supersededFrames: 12, skippedPresents: 3),
                                    elapsedSeconds: 1, sessionID: 1)
        #expect(before.captureDrops == 40)
        #expect(before.rendererSkips == 15)

        let switched = tracker.update(PipelineCounters(capturedFrames: 120, presentedFrames: 120, captureDrops: 41, supersededFrames: 12, skippedPresents: 3),
                                      elapsedSeconds: 1, sessionID: 2)
        #expect(switched.captureDrops == 0)
        #expect(switched.rendererSkips == 0)
        #expect(switched.captureFPS == 60)

        let after = tracker.update(PipelineCounters(capturedFrames: 180, presentedFrames: 179, captureDrops: 43, supersededFrames: 13, skippedPresents: 3),
                                   elapsedSeconds: 1, sessionID: 2)
        #expect(after.captureDrops == 2)
        #expect(after.rendererSkips == 1)
    }

    @Test("counters that go backwards (renderer rebuilt) never report negative numbers")
    func neverNegative() {
        var tracker = FrameTelemetryTracker()
        _ = tracker.update(PipelineCounters(capturedFrames: 500, presentedFrames: 500, captureDrops: 9), elapsedSeconds: 1, sessionID: 1)
        let t = tracker.update(PipelineCounters(capturedFrames: 10, presentedFrames: 10, captureDrops: 0), elapsedSeconds: 1, sessionID: 1)
        #expect(t.captureFPS == 0 && t.renderFPS == 0 && t.captureDrops == 0 && t.rendererSkips == 0)
    }
}

@Suite("display link vrr pacing")
struct DisplayPacingTests {
    @Test("the display link ticks at the capture rate inside the panel's vrr range")
    func matchesCapture() {
        let range = DisplayPacing.frameRateRange(captureFPS: 59.94, displayMinFPS: 48, displayMaxFPS: 144)
        #expect(range == .init(minimum: 48, maximum: 144, preferred: 59.94))
        #expect(DisplayPacing.frameRateRange(captureFPS: 120, displayMinFPS: 48, displayMaxFPS: 120).preferred == 120)
    }

    @Test("below the vrr floor: smallest whole multiple, above the ceiling: the ceiling")
    func clamps() {
        #expect(DisplayPacing.frameRateRange(captureFPS: 30, displayMinFPS: 48, displayMaxFPS: 120).preferred == 60)
        #expect(DisplayPacing.frameRateRange(captureFPS: 24, displayMinFPS: 48, displayMaxFPS: 120).preferred == 48)
        #expect(DisplayPacing.frameRateRange(captureFPS: 240, displayMinFPS: 48, displayMaxFPS: 144).preferred == 144)
        // fixed 60 hz panel: always 60
        #expect(DisplayPacing.frameRateRange(captureFPS: 59.94, displayMinFPS: 60, displayMaxFPS: 60).preferred == 60)
    }

    @Test("no capture rate yet / garbage screen numbers fall back to the panel max")
    func fallbacks() {
        #expect(DisplayPacing.frameRateRange(captureFPS: nil, displayMinFPS: 48, displayMaxFPS: 120) == .init(minimum: 48, maximum: 120, preferred: 120))
        #expect(DisplayPacing.frameRateRange(captureFPS: .nan, displayMinFPS: 48, displayMaxFPS: 120).preferred == 120)
        let garbage = DisplayPacing.frameRateRange(captureFPS: 59.94, displayMinFPS: .nan, displayMaxFPS: 0)
        #expect(garbage == .init(minimum: 60, maximum: 60, preferred: 60))
    }
}

@Suite("idle sleep prevention")
struct SleepPreventionPolicyTests {
    @Test("live visible video keeps the mac awake")
    func activePlayback() {
        #expect(SleepPreventionPolicy.shouldPreventSleep(isRunning: true,
                                                         framesFlowing: true,
                                                         hasLiveSignal: true,
                                                         isFrozen: false,
                                                         isWindowVisible: true,
                                                         isTerminating: false))
    }

    @Test("any idle / standby / hidden / frozen / quit state lets the mac sleep again")
    func releasesWhenNotPlaying() {
        // capture stopped or errored
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: false, framesFlowing: true, hasLiveSignal: true, isFrozen: false, isWindowVisible: true, isTerminating: false))
        // no frames arriving
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: true, framesFlowing: false, hasLiveSignal: true, isFrozen: false, isWindowVisible: true, isTerminating: false))
        // console asleep / no hdmi signal
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: true, framesFlowing: true, hasLiveSignal: false, isFrozen: false, isWindowVisible: true, isTerminating: false))
        // frame frozen (paused)
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: true, framesFlowing: true, hasLiveSignal: true, isFrozen: true, isWindowVisible: true, isTerminating: false))
        // window minimized / hidden / occluded on another space
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: true, framesFlowing: true, hasLiveSignal: true, isFrozen: false, isWindowVisible: false, isTerminating: false))
        // quitting
        #expect(!SleepPreventionPolicy.shouldPreventSleep(isRunning: true, framesFlowing: true, hasLiveSignal: true, isFrozen: false, isWindowVisible: true, isTerminating: true))
    }
}
