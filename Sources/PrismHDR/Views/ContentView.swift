import PrismHDRCore
import SwiftUI

// edge to edge metal canvas w/ the liquid glass hud floating on top. the hud fades after 2.8s of mouse
// stillness during playback, never while you're hovering it, dragging something or the calibration
// drawer is open

// the hud's liquid glass: one smoked obsidian .regular material for standby + the live hud alike, always
// paired w/ a dark locked color scheme so nothing flips light or washes out over a 1000 nit sky. .clear is
// only kept for purely optical layers (the quartz slab). no blanket dark tint, so the system's glass
// transparency / tint setting still drives the look natively. .tint is only ever state: the reconnect /
// frozen / raw hdr accent, a compressed signal, a studio conflict
enum HUDGlass {
    static let mediaControl = Glass.clear // optical only layers, never a control
    static let panel = Glass.regular

    // obsidian beam optical accents: restrained ice cyan + warm gold indicators, never muddy orange
    static let iceCyan = Color(red: 0.392, green: 0.824, blue: 1.0)    // #64D2FF
    static let iceCyanInk = Color(red: 0.843, green: 0.949, blue: 1.0) // #D7F2FF
    static let warmGold = Color(red: 0.961, green: 0.769, blue: 0.318) // #F5C451
    static let readyGreen = Color(red: 0.188, green: 0.820, blue: 0.345) // #30D158

    // semantic state tints on the obsidian glass (always under a dark color scheme)
    static let cyanAccent = Glass.regular.tint(iceCyan.opacity(0.22))
    static let alert = Glass.regular.tint(Color(red: 0.92, green: 0.22, blue: 0.22).opacity(0.38))
    static let warning = Glass.regular.tint(warmGold.opacity(0.22))

    // outer radii of the non capsule glass, everything nested inside goes concentric to these
    static let panelRadius: CGFloat = 28
    static let shelfRadius: CGFloat = 24
    static let legendRadius: CGFloat = 20
}

// foreground ink on the obsidian glass: bright + crisp so it holds 4.5:1 over a white hdr sky (w/ the
// top scrim), never the washed out system secondary
enum HUDInk {
    static let primary = Color.white
    static let metric = Color.white.opacity(0.88)
    static let secondary = Color.white.opacity(0.68)
    // standby toolbar + edr capsule: same ink whether the card is there or not, state is carried by the sf
    // symbol's tint (ice cyan when live, this quiet silver when absent), never by fading the words
    static let standbyStatus = Color.white.opacity(0.88)
    static let standbyGlyph = Color.white.opacity(0.80)
}

// a window that isn't key (you clicked into discord / safari next to the game) recedes its hud a touch,
// like first party apps do, and snaps back the moment it's active again. opacity only: a saturation
// filter over glass would flatten the live backdrop
private struct InactiveWindowRecede: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        content
            .opacity(appearsActive ? 1 : 0.72)
            .animation(.smooth(duration: 0.25), value: appearsActive)
    }
}

extension View {
    func recedesWhenInactive() -> some View {
        modifier(InactiveWindowRecede())
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var lastHoverLocation: CGPoint?
    // the standby <-> live choreography + the geometry it shares w/ the shader + the top bar
    @State private var stage = StageCoordinator()
    @State private var layout = StageLayout()

    var body: some View {
        ZStack {
            Color.black

            if let renderer = model.renderer {
                // always exactly 1:1 w/ the window: the renderer maps each drawable pixel back to a window
                // point (in.position / backing scale) to evaluate the liquid portal, sub pixel locked to the
                // darkroom's half of the same water surface
                HDRCanvas(renderer: renderer, display: model.display)
            }

            // reduce motion only: the picture surfaces from a 32% dim as the crossfade runs. w/ motion the
            // dim lives inside HDRShaders.metal, just behind the liquid front
            if reduceMotion {
                Color.black
                    .opacity(0.32 * stage.liveDim)
                    .allowsHitTesting(false)
            }

            // appkit view right above the video: click drags the window, double click toggles fullscreen,
            // pointer movement over the picture wakes the hud
            WindowInteractionView(onActivity: { model.hud.registerActivity() },
                                  // never fullscreen from a double click on the standby screen
                                  canToggleFullScreen: { model.idleReason == nil },
                                  isPopoverOpen: { model.hud.popoverOpen },
                                  isHUDVisible: { model.hud.isVisible }) {
                model.toggleFullScreen()
            }

            if model.settings.splitCompare && stage.isLive {
                SplitDividerOverlay()
                    .transition(.opacity)
            }

            if stage.standbyMounted {
                AmbientIdleView(reason: stage.standbyReason, stage: stage, layout: layout)
            }

            HUDOverlay(stage: stage, layout: layout)

            FlashOverlay(trigger: model.flashCount)
        }
        .coordinateSpace(.named(StageLayout.space))
        // the root is the window edge to edge: the portal's window space (pt) for both shaders
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            layout.windowSize = size
        }
        .ignoresSafeArea()
        .onContinuousHover(coordinateSpace: .local) { phase in
            // only real pointer movement wakes the hud: a resting pointer can still fire hover phases
            // (scrolling content, window moves), and .ended is the pointer leaving, not activity
            guard case .active(let location) = phase else {
                lastHoverLocation = nil
                return
            }
            if let last = lastHoverLocation, hypot(location.x - last.x, location.y - last.y) <= 1.5 { return }
            lastHoverLocation = location
            model.hud.registerActivity()
        }
        .background(WindowAccessor { window in model.attach(window: window) })
        // the stage coordinator owns every standby <-> live animation (no blanket animation on idleReason)
        .onChange(of: model.idleReason, initial: true) { _, reason in
            stage.sync(to: reason, model: model, reduceMotion: reduceMotion)
        }
        // the portal's geometry (both shaders + the renderer's track) follows the window, the emblem + the
        // backing scale live
        .onChange(of: layout.windowSize, initial: true) { pushPortalGeometry() }
        .onChange(of: layout.emblemCenter) { pushPortalGeometry() }
        .onChange(of: displayScale) { pushPortalGeometry() }
        .animation(.smooth(duration: 0.3), value: model.settings.splitCompare)
    }

    private func pushPortalGeometry() {
        stage.updatePortalGeometry(windowSize: layout.windowSize, emblemCenter: layout.emblemCenter,
                                   displayScale: displayScale)
    }
}

// MARK: - hud layer

// the one UnifiedTopBar is always mounted (standby + live), it decides which capsules exist: live ones only
// while the hud is up, so once hidden there's no zero opacity glass left behind for the window server to
// keep re-blurring over every gameplay frame. no bottom dock, so the lower picture stays completely clear.
// layer order: standby layer < top bar < toast < calibration drawer
struct HUDOverlay: View {
    @Environment(AppModel.self) private var model
    let stage: StageCoordinator
    let layout: StageLayout

    var body: some View {
        // live playback chrome stays off the standby screen; toasts + calibration drawer still work anywhere
        let isLive = stage.isLive
        let visible = model.hud.isVisible && isLive
        let fullScreen = model.isFullScreen
        ZStack(alignment: .top) {
            // the top scrim also stays under a toast, so its glass always lands on the dimming layer
            TopEdgeScrim()
                .opacity(visible || model.toast != nil ? 1 : 0)
                .allowsHitTesting(false)

            UnifiedTopBar(stage: stage, layout: layout)
                // windowed: vertically centred on the unified titlebar traffic lights (~9 pt top inset)
                .padding(.top, fullScreen ? 14 : max(model.trafficLightCenterY - UnifiedTopBar.height / 2, 9))
                .padding(.leading, fullScreen ? 18 : model.trafficLightTrailingX + 14)
                .padding(.trailing, fullScreen ? 18 : 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .recedesWhenInactive()

            if visible && model.settings.falseColorHeatmap {
                HeatmapLegend()
                    .padding(.leading, 18)
                    .padding(.bottom, 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .recedesWhenInactive()
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            if let toast = model.toast {
                ToastView(toast: toast)
                    .padding(.top, fullScreen ? 62 : 58)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            HStack(spacing: 0) {
                Spacer(minLength: 0)
                // animated by toggleCalibration's own withAnimation, no second animation stacked on it
                if model.hud.calibrationOpen {
                    CalibrationPanel()
                        .padding(.top, fullScreen ? 60 : 56)
                        .padding(.bottom, 18)
                        .padding(.trailing, 14)
                        .recedesWhenInactive()
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.smooth(duration: 0.35), value: fullScreen)
        .animation(.smooth(duration: 0.3), value: model.settings.falseColorHeatmap)
    }
}

// the dimming layer under the top toolbar: a soft vignette so the white symbols + text keep >= 4.5:1 over
// a dark ps5 menu and a 1000 nit sky alike. light bc the obsidian glass carries its own dark locked
// contrast. a plain gradient (no glass), faded w/ the hud. top only: no dock means no bottom scrim
struct TopEdgeScrim: View {
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(stops: Self.falloff(peak: 0.42), startPoint: .top, endPoint: .bottom)
                .frame(height: 96)
            Spacer(minLength: 0)
        }
    }

    // smoothstep falloff: stays dense where the pills sit, then eases out to nothing, no visible band
    // where the scrim ends
    static func falloff(peak: Double, color: Color = .black) -> [Gradient.Stop] {
        stride(from: 0.0, through: 1.0, by: 0.125).map { t in
            let eased = t * t * (3 - 2 * t)
            return Gradient.Stop(color: color.opacity(peak * (1 - eased)), location: t)
        }
    }
}

// MARK: - split compare divider

struct SplitDividerOverlay: View {
    @Environment(AppModel.self) private var model
    @State private var dragging = false

    // keeps the sdr / hdr chips fully on the picture even w/ the divider pushed to an edge
    static let chipInset: CGFloat = 90

    var body: some View {
        let shown = model.hud.isVisible || dragging
        GeometryReader { proxy in
            // the renderer letterboxes the *decoded* frame, so the handle tracks that aspect
            let rect = aspectFitRect(content: model.displayAspect, in: proxy.size)
            let x = rect.minX + rect.width * model.settings.splitPosition
            let chipX = min(max(x, rect.minX + Self.chipInset), max(rect.maxX - Self.chipInset, rect.minX + Self.chipInset))

            ZStack(alignment: .topLeading) {
                Color.clear

                // same deal as the hud: the glass chips + handle only exist while they're shown
                if shown {
                    HStack(spacing: 6) {
                        SplitChip(text: "SDR", symbol: "circle.lefthalf.filled", symbolTint: HUDInk.secondary)
                        Spacer().frame(width: 28)
                        SplitChip(text: "HDR", symbol: "sun.max.fill", symbolTint: HUDGlass.warmGold)
                    }
                    .fixedSize()
                    .position(x: chipX, y: rect.minY + 96)
                    .allowsHitTesting(false)
                    .transition(.opacity)

                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HUDInk.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                        // a real control, so interactive obsidian glass: live pointer specular + press bounce
                        .glassEffect(HUDGlass.panel.interactive(), in: .circle)
                        .environment(\.colorScheme, .dark)
                        .scaleEffect(dragging ? 1.12 : 1)
                        .position(x: x, y: rect.midY)
                        .onHover { model.hud.setHovering(.splitDivider, $0) }
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("split"))
                                .onChanged { value in
                                    if !dragging {
                                        dragging = true
                                        model.hud.setDragging(true)
                                    }
                                    let fraction = (value.location.x - rect.minX) / max(rect.width, 1)
                                    model.settings.splitPosition = min(max(fraction, 0.02), 0.98)
                                }
                                .onEnded { _ in
                                    dragging = false
                                    model.hud.setDragging(false)
                                }
                        )
                        .animation(.bouncy(duration: 0.3), value: dragging)
                        .transition(.opacity)
                }
            }
            .coordinateSpace(name: "split")
        }
        .allowsHitTesting(shown)
        .recedesWhenInactive()
        .animation(.smooth(duration: 0.4), value: shown)
    }
}

// mid picture w/ no scrim under it, so dark locked obsidian glass holds the label (no text shadow hack).
// read only, so never interactive. icon tints echo the top bar's signal glyph (gold hdr, silver sdr)
private struct SplitChip: View {
    let text: String
    let symbol: String
    let symbolTint: Color

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(HUDInk.primary)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(symbolTint)
        }
        .font(.system(size: 11, weight: .semibold))
        .tracking(0.4)
        .padding(.horizontal, 11)
        .frame(height: 28)
        .glassEffect(HUDGlass.panel, in: .capsule)
        .environment(\.colorScheme, .dark)
    }
}

func aspectFitRect(content: CGSize, in container: CGSize) -> CGRect {
    guard content.width > 0, content.height > 0, container.width > 0, container.height > 0 else {
        return CGRect(origin: .zero, size: container)
    }
    let scale = min(container.width / content.width, container.height / content.height)
    let size = CGSize(width: content.width * scale, height: content.height * scale)
    return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2, width: size.width, height: size.height)
}

// MARK: - heatmap legend

struct HeatmapLegend: View {
    private let bands: [(String, Color)] = [
        ("< 100", Color(white: 0.45)),
        ("100–200", Color(red: 0.15, green: 0.45, blue: 1.0)),
        ("200–400", Color(red: 0.2, green: 0.9, blue: 0.35)),
        ("400–1000", Color(red: 1.0, green: 0.85, blue: 0.1)),
        ("1000–4000", Color(red: 1.0, green: 0.2, blue: 0.15)),
        ("4000+", Color(red: 1.0, green: 0.25, blue: 1.0)),
    ]

    // a text panel, so plain untinted regular glass (the system diffuses the video under it), the swatches
    // concentric to its corners. the 4 pt floor sits just above what the corner nearest swatch resolves to
    // (20 - ~16), so all six come out identical
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HUDGlass.legendRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Label("Luminance (nits)", systemImage: "thermometer.sun")
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.65)
                .textCase(.uppercase)
                .foregroundStyle(HUDInk.secondary)
            ForEach(bands, id: \.0) { band in
                HStack(spacing: 8) {
                    // hairline rim so the grey < 100 swatch stays sharp on the smoked glass
                    ConcentricRectangle(corners: .concentric(minimum: 4), isUniform: true)
                        .fill(band.1)
                        .overlay(ConcentricRectangle(corners: .concentric(minimum: 4), isUniform: true)
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                        .frame(width: 14, height: 10)
                    Text(band.0)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HUDInk.metric)
                }
            }
        }
        .padding(14)
        .containerShape(shape)
        .glassEffect(HUDGlass.panel, in: shape)
        .environment(\.colorScheme, .dark)
        .glassEffectTransition(.materialize)
    }
}

// MARK: - toast + flash

struct ToastView: View {
    let toast: ToastMessage

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(toast.isError ? HUDInk.primary : HUDGlass.iceCyan)
            Text(toast.text)
                .foregroundStyle(HUDInk.primary)
                .lineLimit(1)
        }
        .font(.system(size: 12.5, weight: .semibold))
        .padding(.horizontal, 16)
        .frame(height: 36)
        // dark locked obsidian glass, red tinted only when it's really an error
        .glassEffect(toast.isError ? HUDGlass.alert : HUDGlass.panel, in: .capsule)
        .environment(\.colorScheme, .dark)
        .glassEffectTransition(.materialize)
    }
}

// camera shutter: an instant spike, then a quick ease out. a keyframe track (not two chained state
// writes) so back to back snapshots restart cleanly every time
struct FlashOverlay: View {
    let trigger: Int

    var body: some View {
        Color.white
            .allowsHitTesting(false)
            .keyframeAnimator(initialValue: 0.0, trigger: trigger) { content, opacity in
                content.opacity(opacity)
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(0.72, duration: 0.02)
                    CubicKeyframe(0, duration: 0.42)
                }
            }
    }
}
