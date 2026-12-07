import PrismHDRCore
import QuartzCore
import SwiftUI

// one choreographer for the whole standby <-> live stage, owned by ContentView. model.idleReason says what
// *should* be on screen, the coordinator decides how it gets there:
//   standby -> standby  only the copy crossfades, the darkroom + quartz mark stay put
//   standby -> live     after one live frame lands, the liquid portal opens from the emblem outward: one
//                       organic water surface (LiquidPortalTrack) the darkroom parts along + the live renderer
//                       refracts + lights the hdr picture through, the picture surfaces from a dim behind the
//                       front, the mark + copy release, and the top bar's persistent capsules
//                       go viscous: their facing glass edges reach into one fused liquid body (fuse), the
//                       inks crossfade + widths stretch inside it (swap, the playback droplet buds off the
//                       source capsule), the neck stretches, pinches off + recoils (split). no text or icon
//                       ever slides. once it's done the whole standby layer (TimelineView + shader) unmounts
//   live -> standby     after a 400 ms debounce (real hardware only: a brief hdmi re-sync never flickers the
//                       standby screen), popovers close, the hud wakes in place if it had auto hidden, the
//                       playback droplet's controls dissolve, the capsules fuse -> swap -> split back (the
//                       bare droplet retracts into the source capsule), the portal closes in from the edges
//                       over the last frame, then the mark settles in + the copy surfaces last
// mid flight reversals just retarget: a new portal sweep starts from exactly where the water is this frame
// (scaled duration), and every step is generation stamped, so a stale completion or a pending stagger from
// an abandoned transition can never land

enum StagePhase: Equatable {
    case standby(IdleReason)
    case live

    var isLive: Bool { self == .live }

    var reason: IdleReason? {
        if case .standby(let reason) = self { return reason }
        return nil
    }
}

// where the standby mark + copy are in their entrance / exit choreography
enum StandbyContentPhase: Equatable {
    case shown
    case departed // released on the way to live (mark lifted, copy drifted up + defocused)
    case arriving // parked just below their resting spot, about to settle in
}

// the stage's shared geometry, all in ContentView's root coordinate space (== window points, origin top
// left). measured by the standby layout (the top bar's halves only while standby), so the shader's velvet
// holds rock still during the iris
@MainActor
@Observable
final class StageLayout {
    nonisolated static let space = "prism.stage"

    var pillRect: CGRect = .zero
    var dockRect: CGRect = .zero
    var textRect: CGRect = .zero
    var emblemCenter: CGPoint? = nil
    // the whole root (== the window's content, edge to edge)
    var windowSize: CGSize = .zero
}

@MainActor
@Observable
final class StageCoordinator {
    private(set) var presented: StagePhase = .standby(.starting)
    // the standby layer (backdrop shader, quartz mark, copy) is in the hierarchy at all
    private(set) var standbyMounted = true
    private(set) var contentPhase: StandbyContentPhase = .shown
    // a stage transition is running: the playback droplet buds / retracts (matched geometry) instead of
    // materializing, + the live capsules never drift on the hud's auto hide transition
    private(set) var morphInFlight = false
    // the frame locked portal sweep both shaders sample (the darkroom thru TimelineView, the live renderer
    // thru its display link). pushed to the renderer synchronously on every change
    private(set) var portalTrack: LiquidPortalTrack = .settledStandby
    // a portal sweep is on screen: the darkroom redraws every display frame + the display link runs flat out
    private(set) var isPortalSweeping = false
    // swiftui animated twins of the track's iris + dim (same curve + duration), only for the reduce motion
    // crossfade / dim overlay + the static fallback backdrop. 0 = closed darkroom, 1 = fully open
    private(set) var irisProgress: Double = 0
    // 0 when live, 1 in standby
    private(set) var liveDim: Double = 1
    // how far (pt) each bar capsule's glass reaches past its resting edge toward its neighbours. 0 at rest
    // (a 10 pt gap), restGap / 2 = fully fused (gap 0), 0.6 = the stretched neck just before it snaps,
    // -1.8 = the recoil right after. only the glass edges move, never the content inside
    private(set) var barReach: CGFloat = 0
    // the bar's container blends from 9 pt instead of 4 pt, so the split's neck holds longer + snaps
    // late. only ever flipped while the gap is >= 10 pt, where both spacings are invisible
    private(set) var liquidBlend = false
    // the playback droplet's controls are on screen: off while it buds out of (or retracts back into) the
    // source capsule, so only bare liquid glass moves
    private(set) var dropletContentVisible = false
    // what the standby layer shows, kept thru the exit so the copy doesn't blank mid fade
    private(set) var standbyReason: IdleReason = .starting

    var isLive: Bool { presented.isLive }
    var standbyContentVisible: Bool { contentPhase == .shown }

    @ObservationIgnored private var disconnectDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var staggerTask: Task<Void, Never>?
    // the running portal sweep's completion, + a stamp so a superseded sweep never ends a newer one
    @ObservationIgnored private var sweepTask: Task<Void, Never>?
    @ObservationIgnored private var sweepID = 0
    @ObservationIgnored private var generation = 0
    // a flip waiting for its frame stagger (live -> standby / standby -> live)
    @ObservationIgnored private var standbyStaged = false
    @ObservationIgnored private var liveStaged = false
    // the iris is already moving but the bar's capsules haven't swapped yet (the fused beat)
    @ObservationIgnored private var standbySwapPending = false
    @ObservationIgnored private var liveSwapPending = false
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var synced = false
    @ObservationIgnored private weak var model: AppModel?

    static let disconnectDebounce: Duration = .milliseconds(400)
    // long enough for a render pass: morphInFlight has to be on screen before a capsule is removed (a
    // removed view keeps the glass transition it was last rendered with), and a freshly mounted standby
    // layer has to render once at iris 1 before it can animate closed
    static let frameStagger: Duration = .milliseconds(25)
    // going live: the first live frame is on the canvas before the iris starts opening onto it
    static let liveFrameStagger: Duration = .milliseconds(50)
    // fuse -> swap -> split: the capsules swap 160 ms after they start fusing, the droplet's controls
    // crystallize 90 ms after that, the neck starts to stretch + split at t0 + 340 ms
    static let swapDelay: Duration = .milliseconds(160)
    static let dropletRevealDelay: Duration = .milliseconds(90)
    static let splitDelay: Duration = .milliseconds(180)

    // resting gap between neighbouring capsules (each one keeps half of it as invisible padding)
    nonisolated static let restGap: CGFloat = 10
    // reduce motion: a short plain crossfade instead of the liquid
    static let reducedSweepDuration = 0.22
    // a mid flight reversal runs at least this share of a full sweep, so it never snaps
    static let minimumSweepShare = 0.25

    // the facing glass edges accelerate into each other (ease in), so they meet w/ momentum + fuse
    private static let fuseAnimation: Animation = .timingCurve(0.55, 0.0, 0.85, 0.30, duration: 0.17)
    // the widths stretch + the inks crossfade inside the fused body
    private static let swapAnimation: Animation = .spring(duration: 0.50, bounce: 0.12)
    // split: the neck draws out to 8.8 pt (still inside the 9 pt blend), snaps, then the droplets jiggle
    private static let neckStretchAnimation: Animation = .timingCurve(0.30, 0.0, 0.60, 1.0, duration: 0.24)
    private static let pinchAnimation: Animation = .easeOut(duration: 0.07)
    private static let recoilAnimation: Animation = .spring(duration: 0.36, bounce: 0.32)
    private static let neckReach: CGFloat = 0.6
    private static let recoilReach: CGFloat = -1.8
    private static let dropletShowAnimation: Animation = .smooth(duration: 0.22)
    private static let dropletHideAnimation: Animation = .easeOut(duration: 0.10)
    private static let reducedAnimation: Animation = .easeInOut(duration: 0.22)

    // the swiftui twin of a portal sweep: the track's exact curve + duration
    private func irisAnimation(opening: Bool, duration: Double) -> Animation {
        if reduceMotion { return .easeInOut(duration: duration) }
        let c = opening ? LiquidPortalTrack.openCurve : LiquidPortalTrack.closeCurve
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    // where the emblem sits until the mark reports in (the column's resting spot), shared w/ the backdrop
    nonisolated static func defaultEmblem(in size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2, y: size.height * 0.42)
    }

    // MARK: portal track

    // the window (pt), the emblem the portal opens from (pt) + the backing scale, from ContentView's root
    // measurement. mid sweep too: the track only carries geometry, the sweep's timing is untouched
    func updatePortalGeometry(windowSize: CGSize, emblemCenter: CGPoint?, displayScale: CGFloat) {
        guard windowSize.width >= 1, windowSize.height >= 1 else { return }
        let emblem = emblemCenter ?? Self.defaultEmblem(in: windowSize)
        var track = portalTrack
        track.windowWidth = Double(windowSize.width)
        track.windowHeight = Double(windowSize.height)
        track.emblemX = Double(emblem.x)
        track.emblemY = Double(emblem.y)
        track.backingScale = Double(max(displayScale, 1))
        guard track != portalTrack else { return }
        publish(track)
    }

    // the one place the track changes: swiftui (observation) + the renderer (lock) see it in the same turn
    private func publish(_ track: LiquidPortalTrack) {
        portalTrack = track
        model?.renderer?.setPortalTrack(track)
    }

    // the portal at rest, geometry kept
    private func settlePortal(open: Bool) {
        var track = open ? LiquidPortalTrack.settledLive : LiquidPortalTrack.settledStandby
        track.windowWidth = portalTrack.windowWidth
        track.windowHeight = portalTrack.windowHeight
        track.emblemX = portalTrack.emblemX
        track.emblemY = portalTrack.emblemY
        track.backingScale = portalTrack.backingScale
        track.reduceMotion = reduceMotion
        sweepTask?.cancel()
        sweepTask = nil
        sweepID += 1
        publish(track)
        setSweeping(false)
    }

    // starts a sweep from wherever the water is this instant (a reversal continues from the live sample,
    // over a proportionally shorter run) + returns its duration (s)
    private func sweepPortal(opening: Bool) -> Double {
        let now = Date().timeIntervalSinceReferenceDate
        let clockOffset = now - CACurrentMediaTime()
        let current = portalTrack.sample(atRefTime: now)
        let target = opening ? 1.0 : 0.0
        let full = reduceMotion ? Self.reducedSweepDuration
                                : (opening ? LiquidPortalTrack.openDuration : LiquidPortalTrack.closeDuration)
        let duration = full * min(max(abs(target - current.iris), Self.minimumSweepShare), 1)
        var track = portalTrack
        track.startRefTime = now
        track.duration = duration
        track.fromIris = current.iris
        track.targetIris = target
        track.fromDim = current.dim
        track.targetDim = opening ? 0 : 1
        track.opening = opening
        track.clockOffset = clockOffset
        track.reduceMotion = reduceMotion
        sweepTask?.cancel()
        sweepTask = nil
        sweepID += 1
        publish(track)
        setSweeping(true)
        return duration
    }

    // runs `done` once the sweep that's current right now has fully played out, unless a newer sweep (or a
    // settle) took over first
    private func completeSweep(after duration: Double, _ done: @escaping @MainActor (StageCoordinator) -> Void) {
        let id = sweepID
        sweepTask = Task { [weak self] in
            // + ~2 frames so both halves have drawn the final at rest frame before anything unmounts
            try? await Task.sleep(for: .seconds(duration + 0.034))
            guard let self, !Task.isCancelled, id == self.sweepID else { return }
            self.sweepTask = nil
            self.setSweeping(false)
            done(self)
        }
    }

    private func setSweeping(_ sweeping: Bool) {
        if isPortalSweeping != sweeping { isPortalSweeping = sweeping }
        model?.setPortalSweeping(sweeping)
    }

    // MARK: driving

    func sync(to reason: IdleReason?, model: AppModel, reduceMotion: Bool) {
        self.model = model
        self.reduceMotion = reduceMotion
        guard synced else {
            synced = true
            settle(at: reason)
            return
        }

        switch (presented, reason) {
        case (.standby, let reason?):
            // a go live that never got to swap the bar (staged, or mid fuse): abandon it + close the iris
            // back over the picture from wherever it got to
            if liveStaged || liveSwapPending {
                invalidate()
                liveStaged = false
                liveSwapPending = false
                morphInFlight = false
                restoreGap()
                closeIris(generation)
            }
            guard presented != .standby(reason) else { return }
            // standby -> standby: the darkroom + mark stay undisturbed, only the words crossfade
            withAnimation(reduceMotion ? Self.reducedAnimation : .smooth(duration: 0.28)) {
                standbyReason = reason
                presented = .standby(reason)
            }

        case (.standby, nil):
            guard !liveStaged, !liveSwapPending else { return }
            goLive()

        case (.live, nil):
            // the signal came back inside the debounce (or before the bar swapped): nothing to undo on the
            // bar, the iris just reopens from wherever it got to
            disconnectDebounceTask?.cancel()
            disconnectDebounceTask = nil
            if standbyStaged || standbySwapPending {
                invalidate()
                standbyStaged = false
                standbySwapPending = false
                morphInFlight = false
                if standbyMounted {
                    commitLive(generation)
                } else {
                    setDropletContent(true)
                    restoreGap()
                }
            }

        case (.live, let reason?):
            guard disconnectDebounceTask == nil, !standbyStaged, !standbySwapPending else { return }
            switch reason {
            case .permission, .rendererFailed:
                // nothing will re-sync these, show them right away
                enterStandby(reason)
            default:
                // the demo's simulated unplug is deliberate + instant, only real hdmi gets the debounce
                if model.isDemoMode {
                    enterStandby(reason)
                    return
                }
                disconnectDebounceTask = Task { [weak self] in
                    try? await Task.sleep(for: Self.disconnectDebounce)
                    guard let self, !Task.isCancelled else { return }
                    self.disconnectDebounceTask = nil
                    guard self.presented.isLive, let model = self.model, let latest = model.idleReason else { return }
                    self.enterStandby(latest)
                }
            }
        }
    }

    // the very first state, no choreography
    private func settle(at reason: IdleReason?) {
        barReach = 0
        liquidBlend = false
        dropletContentVisible = reason == nil
        if let reason {
            presented = .standby(reason)
            standbyReason = reason
            standbyMounted = true
            contentPhase = .shown
            irisProgress = 0
            liveDim = 1
        } else {
            presented = .live
            standbyMounted = false
            contentPhase = .departed
            irisProgress = 1
            liveDim = 0
        }
        // also hands the renderer its first track (+ the geometry measured so far)
        settlePortal(open: reason == nil)
    }

    private func invalidate() {
        generation += 1
        staggerTask?.cancel()
        staggerTask = nil
    }

    // a reversal caught the capsules fused (or mid split): let them split apart again from wherever they are
    private func restoreGap() {
        guard barReach != 0 || liquidBlend else { return }
        split(generation)
    }

    // MARK: liquid bar

    // the facing glass edges reach into each other until the capsules are one liquid body. the content
    // inside never moves. the blend spacing widens first, while the gap is still the full 10 pt
    private func fuse() {
        Self.unanimated { liquidBlend = true }
        withAnimation(Self.fuseAnimation) {
            barReach = Self.restGap / 2
        }
    }

    // stretch the neck (still blended) -> pinch it off -> the droplets recoil + jiggle to rest, then the
    // blend narrows back to 4 pt. every step is generation stamped: a newer transition owns the bar, it
    // will fuse or split again itself
    private func split(_ gen: Int) {
        guard !reduceMotion else {
            withAnimation(Self.reducedAnimation) { barReach = 0 }
            liquidBlend = false
            return
        }
        withAnimation(Self.neckStretchAnimation, completionCriteria: .logicallyComplete) {
            barReach = Self.neckReach
        } completion: { [weak self] in
            guard let self, gen == self.generation else { return }
            withAnimation(Self.pinchAnimation, completionCriteria: .logicallyComplete) {
                self.barReach = Self.recoilReach
            } completion: { [weak self] in
                guard let self, gen == self.generation else { return }
                withAnimation(Self.recoilAnimation, completionCriteria: .removed) {
                    self.barReach = 0
                } completion: { [weak self] in
                    // not generation gated: the gap is back to 10 pt, where the narrower blend is invisible.
                    // a newer fuse that already took over has moved barReach, so it keeps its blend
                    guard let self, self.barReach == 0 else { return }
                    self.liquidBlend = false
                }
            }
        }
    }

    private func setDropletContent(_ visible: Bool) {
        guard dropletContentVisible != visible else { return }
        withAnimation(visible ? Self.dropletShowAnimation : Self.dropletHideAnimation) {
            dropletContentVisible = visible
        }
    }

    private static func unanimated(_ body: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, body)
    }

    // MARK: standby -> live

    private func goLive() {
        invalidate()
        disconnectDebounceTask?.cancel()
        disconnectDebounceTask = nil
        standbyStaged = false
        standbySwapPending = false
        let gen = generation
        model?.hud.registerActivity()
        morphInFlight = true
        liveStaged = true
        staggerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.liveFrameStagger)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.staggerTask = nil
            self.liveStaged = false
            self.commitLive(gen)
        }
    }

    // t0 portal opens + capsules fuse, t0 + 160 ms the inks swap (playback droplet buds), t0 + 250 ms its
    // controls crystallize, t0 + 340 ms the neck stretches + splits. also the reopen path of a reversal
    // caught before the bar swapped back (already live, no swap: the droplet's controls come back + the
    // bar splits from wherever it got to)
    private func commitLive(_ gen: Int) {
        let swap = !presented.isLive
        openIris(gen)
        guard swap else {
            setDropletContent(true)
            restoreGap()
            return
        }
        guard !reduceMotion else {
            // reduce motion: no reach / blend, just the width change + crossfade (playback materializes)
            withAnimation(Self.reducedAnimation) {
                presented = .live
                dropletContentVisible = true
            }
            return
        }
        liveSwapPending = true
        fuse()
        staggerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.swapDelay)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.liveSwapPending = false
            withAnimation(Self.swapAnimation) {
                self.presented = .live
            }
            try? await Task.sleep(for: Self.dropletRevealDelay)
            guard !Task.isCancelled, gen == self.generation else { return }
            self.setDropletContent(true)
            try? await Task.sleep(for: Self.splitDelay - Self.dropletRevealDelay)
            guard !Task.isCancelled, gen == self.generation else { return }
            self.staggerTask = nil
            self.split(gen)
        }
    }

    private func openIris(_ gen: Int) {
        // already fully open (a reversal before the close ever started): nothing to sweep, settle + finish
        // right here
        guard irisProgress < 1 else {
            Self.unanimated {
                contentPhase = .departed
                liveDim = 0
            }
            settlePortal(open: true)
            finishLive(gen)
            return
        }
        // the water sweeps on the track (both shaders, every frame), the swiftui twins ride the same curve.
        // the mark + copy release on their own (shorter) curves via AmbientIdleView's .animation(value:)
        let duration = sweepPortal(opening: true)
        withAnimation(irisAnimation(opening: true, duration: duration)) {
            contentPhase = .departed
            irisProgress = 1
            liveDim = 0
        }
        completeSweep(after: duration) { $0.finishLive(gen) }
    }

    private func finishLive(_ gen: Int) {
        guard gen == generation else { return }
        // fully open: the whole standby layer goes, TimelineView + shader included. the bar's split runs a
        // touch past the portal + finishes on its own
        Self.unanimated {
            standbyMounted = false
            morphInFlight = false
            if presented.isLive && !liveSwapPending { dropletContentVisible = true }
        }
        // the 2.8 s auto hide countdown starts after the morph, not during it
        model?.hud.registerActivity()
    }

    // MARK: live -> standby

    private func enterStandby(_ reason: IdleReason) {
        guard let model else { return }
        invalidate()
        disconnectDebounceTask?.cancel()
        disconnectDebounceTask = nil
        liveStaged = false
        liveSwapPending = false
        let gen = generation
        model.hud.dismissPopovers()

        // always a real morph: if the hud had auto hidden, wake it in place (no fade) so the live capsules
        // are on screen to fuse back into the standby ones. the standby layer mounts fully open + parked
        // (invisible), so it has rendered once at iris 1 before the close animates
        let wake = !model.hud.isVisible
        morphInFlight = true
        standbyStaged = true
        Self.unanimated {
            if wake { model.hud.registerActivity(animated: false) }
            if !standbyMounted {
                irisProgress = 1
                contentPhase = .arriving
                standbyReason = reason
                standbyMounted = true
            }
        }
        let wait = wake ? Self.frameStagger * 2 : Self.frameStagger
        staggerTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.staggerTask = nil
            self.standbyStaged = false
            // the reason may have moved on (no signal -> no device) during the stagger
            self.commitStandby(self.model?.idleReason ?? reason, gen)
        }
    }

    // t0 the playback droplet's controls dissolve, the live capsules fuse + the portal closes, t0 + 160 ms
    // the inks swap (the bare droplet retracts into the source capsule), t0 + 340 ms the neck stretches +
    // splits
    private func commitStandby(_ reason: IdleReason, _ gen: Int) {
        closeIris(gen)
        guard !reduceMotion else {
            withAnimation(Self.reducedAnimation) {
                standbyReason = reason
                presented = .standby(reason)
                dropletContentVisible = false
            }
            return
        }
        standbySwapPending = true
        setDropletContent(false)
        fuse()
        staggerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.swapDelay)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.standbySwapPending = false
            let latest = self.model?.idleReason ?? reason
            withAnimation(Self.swapAnimation) {
                self.standbyReason = latest
                self.presented = .standby(latest)
            }
            try? await Task.sleep(for: Self.splitDelay)
            guard !Task.isCancelled, gen == self.generation else { return }
            self.staggerTask = nil
            self.split(gen)
        }
    }

    private func closeIris(_ gen: Int) {
        guard irisProgress > 0 else {
            Self.unanimated {
                contentPhase = .shown
                liveDim = 1
            }
            settlePortal(open: false)
            finishStandby(gen)
            return
        }
        // the water closes back in over the frozen last frame (the renderer keeps redrawing it every vsync
        // while the track is active). the mark settles in once the iris has mostly closed, the copy surfaces
        // last (their delays live in AmbientIdleView's per element animations)
        let duration = sweepPortal(opening: false)
        withAnimation(irisAnimation(opening: false, duration: duration)) {
            irisProgress = 0
            liveDim = 1
            contentPhase = .shown
        }
        completeSweep(after: duration) { $0.finishStandby(gen) }
    }

    private func finishStandby(_ gen: Int) {
        guard gen == generation else { return }
        Self.unanimated {
            morphInFlight = false
        }
        // the darkroom fully covers the canvas now, the frozen last frame can go
        model?.releaseLiveFrame()
    }
}
