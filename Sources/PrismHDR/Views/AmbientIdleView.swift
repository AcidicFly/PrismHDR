import Metal
import PrismHDRCore
import SwiftUI

// obsidian standby screen: a gpu drawn darkroom (StandbyOptics.metal) w/ three swaying, rippling caustic
// light curtains + a refraction pulse every 10s, the hero one crossing straight through the center quartz
// mark at 23 deg. every control lives in the one UnifiedTopBar on the traffic light line (no bottom dock, no
// floor scrim), so the curtains run uninterrupted across the whole lower half. the shader gets the live
// rects of the copy + both halves of the toolbar (StageLayout) so it lays dark velvet under just those, the
// real liquid glass on top then bends the light around those calm zones instead of fighting it for contrast
//
// StageCoordinator choreographs it: going live releases the mark + copy and opens a liquid portal from the
// emblem outward, one organic water surface (LiquidPortalTrack, frame locked) shared by two shaders: this
// darkroom parts along its front w/ a lit, refracting wet lip, while the live renderer bends + lights the hdr
// picture itself through the very same surface. losing the signal closes it back in over the frozen last
// frame + brings the mark, then the copy, back

struct AmbientIdleView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let reason: IdleReason
    let stage: StageCoordinator
    let layout: StageLayout

    var body: some View {
        let phase = stage.contentPhase
        ZStack {
            // stays non-interactive so dragging anywhere on the empty canvas moves the window
            // the portal lives in the shader itself, sampled per frame from the stage's LiquidPortalTrack, so
            // the darkroom parts in lockstep w/ the live renderer's half of the same water surface
            StandbyOpticsBackdrop(iris: stage.irisProgress, track: stage.portalTrack,
                                  sweeping: stage.isPortalSweeping,
                                  textRect: layout.textRect, dockRect: layout.dockRect, pillRect: layout.pillRect,
                                  emblemCenter: layout.emblemCenter)
                .allowsHitTesting(false)

            // one real column, optically centred in the open window, so the mark + copy never touch the
            // toolbar, even at the 460 pt min height
            VStack(spacing: 0) {
                Spacer(minLength: 62)

                VStack(spacing: 28) {
                    // the mark's fixed 120 pt layout slot, measured untransformed so the shader's emblem +
                    // the iris centre never wobble w/ the mark's own entrance / exit scale + drift
                    Color.clear
                        .frame(width: 120, height: 120)
                        .onGeometryChange(for: CGPoint.self) { proxy in
                            let frame = proxy.frame(in: .named(StageLayout.space))
                            return CGPoint(x: frame.midX, y: frame.midY)
                        } action: { center in
                            layout.emblemCenter = center
                        }
                        .overlay {
                            // purely optical: no hit testing, so a click never presses the glass + a drag
                            // anywhere on the emblem moves the window like the rest of the canvas. transform +
                            // opacity only, never blur / compositingGroup (that would flatten the .clear slab)
                            RefractiveQuartzMark()
                                .scaleEffect(markScale(phase))
                                .offset(y: markOffset(phase))
                                .opacity(phase == .shown ? 1 : 0)
                                .animation(markAnimation(phase), value: phase)
                        }
                        .allowsHitTesting(false)

                    // an invisible copy holds the layout + feeds the velvet rect, the visible one rides on top
                    // of it so its drift + blur never move the measured rect
                    StandbyCopy(reason: reason)
                        .hidden()
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StageLayout.space)) } action: { rect in
                            layout.textRect = rect
                        }
                        .overlay {
                            ZStack {
                                // standby -> standby (no device -> no signal ...) only crossfades the words
                                StandbyCopy(reason: reason)
                                    .id(reason.title + "\u{1F}" + reason.detail)
                                    .transition(.opacity)
                            }
                            .offset(y: copyOffset(phase))
                            .blur(radius: copyBlur(phase))
                            .opacity(phase == .shown ? 1 : 0)
                            .animation(copyAnimation(phase), value: phase)
                        }
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 24)

                Spacer(minLength: 40)
            }
        }
        .animation(.smooth(duration: 0.35), value: model.isFullScreen)
    }

    static let obsidian = Color(red: 0.012, green: 0.016, blue: 0.024)

    // MARK: choreography

    // going live: the mark lifts to 110% + dissolves (0.32s). coming back: it settles in from 92% + 6 pt
    // low, once the iris has mostly closed
    private func markScale(_ phase: StandbyContentPhase) -> CGFloat {
        guard !reduceMotion else { return 1 }
        switch phase {
        case .shown: return 1
        case .departed: return 1.10
        case .arriving: return 0.92
        }
    }

    private func markOffset(_ phase: StandbyContentPhase) -> CGFloat {
        guard !reduceMotion else { return 0 }
        return phase == .arriving ? 6 : 0
    }

    private func markAnimation(_ phase: StandbyContentPhase) -> Animation? {
        if reduceMotion { return .easeInOut(duration: 0.22) }
        switch phase {
        case .shown: return .spring(duration: 0.5, bounce: 0.1).delay(0.30)
        case .departed: return .easeOut(duration: 0.32)
        case .arriving: return nil
        }
    }

    // going live: the copy drifts up 8 pt + defocuses (0.22s). coming back: it rises 10 pt into place, last
    private func copyOffset(_ phase: StandbyContentPhase) -> CGFloat {
        guard !reduceMotion else { return 0 }
        switch phase {
        case .shown: return 0
        case .departed: return -8
        case .arriving: return 10
        }
    }

    private func copyBlur(_ phase: StandbyContentPhase) -> CGFloat {
        guard !reduceMotion else { return 0 }
        return phase == .departed ? 5 : 0
    }

    private func copyAnimation(_ phase: StandbyContentPhase) -> Animation? {
        if reduceMotion { return .easeInOut(duration: 0.22) }
        switch phase {
        case .shown: return .spring(duration: 0.5, bounce: 0).delay(0.42)
        case .departed: return .easeOut(duration: 0.22)
        case .arriving: return nil
        }
    }
}

// the standby title + detail copy (detail is white at 74%, StandbyOpticsGPUTests holds it to wcag aa)
private struct StandbyCopy: View {
    let reason: IdleReason

    var body: some View {
        VStack(spacing: 7) {
            Text(reason.title)
                .font(.system(size: 20, weight: .semibold))
                .tracking(-0.25)
                .foregroundStyle(.white.opacity(0.96))
            Text(reason.detail)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.74))
                .lineSpacing(2.5)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - center quartz mark

// a sculpted translucent obsidian housing w/ an etched rear quartz slab, a focused anamorphic light slit
// at 23 deg (lined up w/ the backdrop's hero curtain) + one hero slab of real .clear liquid glass on top,
// which lenses the slit + curtain behind it. the lens focus core breathes w/ the hero curtain's pinch +
// flares softly as the backdrop's refraction pulse crosses the slab. deliberately no
// GlassEffectContainer / compositingGroup / drawingGroup here, any of them would flatten the live glass
//
// geometry (120pt canvas, the app icon mirrors it 1:1):
//   housing     120x120, continuous corner radius 27
//   rear slab   52x62, radius 14, rotated -12 deg, offset (-6, +4)
//   beam        132pt long (clipped to the housing), 23 deg, 1.6pt core + 7pt ice glow, 34x2.5 focus streak,
//               8pt hot core at the exact center
//   front slab  54x64, radius 14, rotated +8 deg, offset (+5, -3), .clear liquid glass
private struct RefractiveQuartzMark: View {
    static let housing = RoundedRectangle(cornerRadius: 27, style: .continuous)
    static let slab = RoundedRectangle(cornerRadius: 14, style: .continuous)
    static let ice = Color(red: 0.486, green: 0.784, blue: 1.0) // #7CC8FF

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        ZStack {
            housingLayer
            rearSlab
            // only the beam redraws per frame, the live glass above it just keeps lensing whatever's under
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || !appearsActive)) { context in
                let t = reduceMotion ? StandbyOptics.heroTime : StandbyOptics.time(at: context.date)
                opticalBeam(StandbyOptics.lensFocus(at: t))
            }
            frontSlab
        }
        .frame(width: 120, height: 120)
        .accessibilityHidden(true)
    }

    // layer 1: sculpted translucent obsidian w/ an anodized directional rim + a faint dome sheen
    private var housingLayer: some View {
        Self.housing
            .fill(LinearGradient(stops: [
                .init(color: Color(red: 0.133, green: 0.149, blue: 0.188).opacity(0.86), location: 0.0), // #222630
                .init(color: Color(red: 0.059, green: 0.067, blue: 0.086).opacity(0.90), location: 0.52), // #0F1116
                .init(color: Color(red: 0.027, green: 0.031, blue: 0.043).opacity(0.94), location: 1.0), // #07080B
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Self.housing
                    .fill(RadialGradient(colors: [.white.opacity(0.09), .white.opacity(0.0)],
                                         center: UnitPoint(x: 0.42, y: 0.0), startRadius: 0, endRadius: 78))
                    .blendMode(.plusLighter)
            }
            .overlay {
                Self.housing
                    .strokeBorder(LinearGradient(stops: [
                        .init(color: .white.opacity(0.28), location: 0.0),
                        .init(color: .white.opacity(0.06), location: 0.55),
                        .init(color: Self.ice.opacity(0.12), location: 1.0),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.62), radius: 22, y: 12)
            .shadow(color: Self.ice.opacity(0.07), radius: 28, y: -2)
    }

    // layer 2: delicate etched rear quartz, smoky + mostly rim so it never clouds the front glass
    private var rearSlab: some View {
        Self.slab
            .fill(LinearGradient(colors: [.white.opacity(0.05), .white.opacity(0.03)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Self.slab
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.06)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.9)
            }
            .frame(width: 52, height: 62)
            .rotationEffect(.degrees(-12))
            .offset(x: -6, y: 4)
    }

    // layer 3: focused anamorphic beam + hot lens focus core, clipped to the housing (no shadows, they'd
    // smear past the clip). breath / flare are 0...1, kept small so it stays calm + dignified
    private func opticalBeam(_ focus: StandbyOptics.LensFocus) -> some View {
        let glow = 0.88 + 0.12 * focus.breath + 0.22 * focus.flare
        return ZStack {
            Capsule()
                .fill(Self.ice.opacity(0.38 * glow))
                .frame(width: 132, height: 7)
                .blur(radius: 3.5)
            Capsule()
                .fill(LinearGradient(stops: [
                    .init(color: .white.opacity(0.0), location: 0.0),
                    .init(color: .white.opacity(0.95), location: 0.44),
                    .init(color: Self.ice.opacity(0.90), location: 0.70),
                    .init(color: Self.ice.opacity(0.0), location: 1.0),
                ], startPoint: .leading, endPoint: .trailing))
                .frame(width: 132, height: 1.6)
            Ellipse()
                .fill(.white.opacity(0.90 + 0.10 * focus.flare))
                .frame(width: 34 * (0.94 + 0.10 * focus.breath + 0.26 * focus.flare), height: 2.5)
                .blur(radius: 1.2)
            Circle()
                .fill(.white.opacity(0.86 + 0.14 * max(focus.breath, focus.flare)))
                .frame(width: 8, height: 8)
                .scaleEffect(0.92 + 0.14 * focus.breath + 0.22 * focus.flare)
                .blur(radius: 2.5)
        }
        .rotationEffect(.degrees(23))
        .frame(width: 120, height: 120)
        .clipShape(Self.housing)
    }

    // layer 4: the hero slab, untouched real clear liquid glass. not .interactive(): it isn't a control, and
    // the interactive press response made the slab bulge up inside the housing on click
    private var frontSlab: some View {
        Color.clear
            .frame(width: 54, height: 64)
            .glassEffect(.clear, in: Self.slab)
            .rotationEffect(.degrees(8))
            .offset(x: 5, y: -3)
    }
}

// MARK: - standby optics backdrop

// gate for the gpu backdrop: only the .app's default.metallib (build-app.sh) carries standbyOptics,
// `swift run` has no metallib so it gets the static fallback instead of a missing shader
enum StandbyOptics {
    static let isAvailable: Bool = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let device = MTLCreateSystemDefaultDevice(),
              let lib = try? device.makeLibrary(URL: url) else { return false }
        return lib.functionNames.contains("standbyOptics")
    }()

    // the shader's phases all repeat every 600s, so t wraps here w/o a visible jump
    static let period: Double = 600
    // composed hero frame shown frozen under reduce motion
    static let heroTime: Double = 137

    // shared clock for the backdrop + the quartz mark so they stay in lockstep
    static func time(at date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
    }

    // mirrors of StandbyOptics.metal's hero curtain constants (curtain a's breathCycles, PULSE_LAPS,
    // PULSE_REACH + the emblem halo flare width)
    private static let heroBreathCycles: Double = 44
    private static let pulseLaps: Double = 60
    private static let pulseReach: Double = 1.7
    private static let flareWidth: Double = 0.22

    struct LensFocus {
        var breath: Double // 0...1, how tightly the hero curtain is pinched at the emblem right now
        var flare: Double  // 0...1, peaks as the refraction pulse crosses the slab
    }

    // the shader's pinch at v = 0 for curtain a (phase 0) + its halo flare, as 0...1 drives for the mark
    static func lensFocus(at t: Double) -> LensFocus {
        let omega = 2 * Double.pi / period
        let breath = heroBreathCycles * omega * t
        let wave = (sin(-breath) + 0.3 * sin(2 * breath + 1.3)) / 1.3
        let pinch = 0.58 + 0.42 * (0.5 + 0.5 * wave)
        let concentrate = (1 / pinch - 1) / (1 / 0.58 - 1)
        let lap = (t * pulseLaps / period).truncatingRemainder(dividingBy: 1)
        let x = (lap - 0.5) * (2 * pulseReach) / flareWidth
        return LensFocus(breath: min(max(concentrate, 0), 1), flare: exp(-x * x))
    }
}

// the darkroom. the shader samples the stage's LiquidPortalTrack at the TimelineView's frame date (the same
// reference clock the live renderer samples at its display link's target presentation time), so the organic
// front + the live picture's refraction move as one. `iris` is the stage's swiftui animated twin of the track,
// only for the reduce motion crossfade + the static fallback
private struct StandbyOpticsBackdrop: View {
    let iris: Double
    let track: LiquidPortalTrack
    // a sweep is running: every display frame (not just 60 fps), never paused
    let sweeping: Bool
    let textRect: CGRect
    let dockRect: CGRect
    let pillRect: CGRect
    let emblemCenter: CGPoint?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            // until the mark reports in, assume the column's resting spot (StageCoordinator's default too)
            let emblem = emblemCenter ?? StageCoordinator.defaultEmblem(in: size)
            if StandbyOptics.isAvailable {
                // 60 fps at rest, full display rate mid sweep. paused under reduce motion / when the window
                // isn't active, but never mid sweep (a paused darkroom would freeze half open). unmounted
                // during playback
                TimelineView(.animation(minimumInterval: sweeping ? nil : 1.0 / 60.0,
                                        paused: reduceMotion || (!appearsActive && !sweeping))) { context in
                    let sample = track.sample(atRefTime: context.date.timeIntervalSinceReferenceDate)
                    let t = reduceMotion ? StandbyOptics.heroTime : sample.t
                    Rectangle()
                        .fill(.black)
                        .colorEffect(ShaderLibrary.default.standbyOptics(
                            .float2(size),
                            .float(Float(t)),
                            .float(Float(displayScale)),
                            Self.rect(textRect),
                            Self.rect(dockRect),
                            Self.rect(pillRect),
                            .float2(emblem),
                            .float(Float(reduceMotion ? 0 : sample.iris))
                        ))
                }
                // reduce motion: no liquid, a plain crossfade
                .opacity(reduceMotion ? 1 - iris : 1)
            } else {
                // no metallib (swift run): a plain crossfade, the live renderer still draws its liquid half
                StandbyStaticBackdrop(emblem: emblem)
                    .opacity(1 - iris)
            }
        }
    }

    private static func rect(_ r: CGRect) -> Shader.Argument {
        .float4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
    }
}

// static fallback (no metallib): the same obsidian base + soft blurred light capsules at the curtain
// angles, all feathered, nothing w/ a hard edge
private struct StandbyStaticBackdrop: View {
    let emblem: CGPoint

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.031, green: 0.039, blue: 0.059),
                                    Color(red: 0.020, green: 0.027, blue: 0.043)],
                           startPoint: .top, endPoint: .bottom)

            Capsule()
                .fill(Color(red: 0.86, green: 0.93, blue: 1.0).opacity(0.16))
                .frame(width: 1400, height: 22)
                .blur(radius: 26)
                .rotationEffect(.degrees(23))
                .position(emblem)
            Capsule()
                .fill(RefractiveQuartzMark.ice.opacity(0.10))
                .frame(width: 1400, height: 10)
                .blur(radius: 14)
                .rotationEffect(.degrees(23))
                .position(x: emblem.x - 10, y: emblem.y + 18)
            Capsule()
                .fill(Color.white.opacity(0.06))
                .frame(width: 1400, height: 30)
                .blur(radius: 34)
                .rotationEffect(.degrees(9))
                .position(x: emblem.x + 180, y: emblem.y - 110)

            RadialGradient(colors: [.clear, .black.opacity(0.38)], center: .center, startRadius: 220, endRadius: 900)
        }
        .clipped()
    }
}
