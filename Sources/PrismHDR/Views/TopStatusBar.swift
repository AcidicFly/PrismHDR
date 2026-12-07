import PrismHDRCore
import SwiftUI

// the one top toolbar, standby + live alike, floating on the traffic light line (no bottom dock at all).
//   standby  [ PrismHDR | 4K X · HDMI ] [ Quit Elgato Studio ] .... [ Privacy ] [ ✦ EDR 16.0× ] [ ↻ Reconnect ]
//   live     [ ☀ HDR10 | PS5 · 4K 60 ] [ ⚠ Elgato Studio ] [ MJPEG ] .. [ ⏸ | 🔊 ] [ Auto · 1440p 60 ⌄ ] [ ⚙︎ ⋯ ⤢ ]
// every shared slot (status, studio, source, tools) is ONE persistent capsule across standby <-> live: a
// MorphSlot inside it crossfades the standby + live inks pinned to a fixed anchor (zero sliding, zero
// scaling) while the glass width stretches between them. only the live hud's auto hide unmounts them.
// each capsule keeps half the 10 pt resting gap as invisible padding on its neighbour facing edges, its
// glass inset by exactly that, so a stage morph can move just the glass edges (StageCoordinator.barReach):
// they reach into one fused liquid body, the inks swap inside it, then the neck stretches, pinches off +
// recoils. the outer window edges never move. while live + auto hidden, the container is empty: zero glass
// layers over the picture

// one glass id per bar position
enum BarSlot: Hashable {
    case status, studio, mjpeg, privacy, playback, source, tools
}

// a capsule whose leading / trailing ends can be inset independently (animatable), the glass shape of
// every bar capsule: inset by the resting half gap on its inner edges, less as it reaches for a neighbour
struct ReachCapsule: Shape {
    var leadingInset: CGFloat
    var trailingInset: CGFloat

    init(leadingInset: CGFloat, trailingInset: CGFloat) {
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
    }

    init(inner: Edge.Set, inset: CGFloat) {
        self.init(leadingInset: inner.contains(.leading) ? inset : 0,
                  trailingInset: inner.contains(.trailing) ? inset : 0)
    }

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(leadingInset, trailingInset) }
        set {
            leadingInset = newValue.first
            trailingInset = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let width = max(rect.width - leadingInset - trailingInset, 0)
        let body = CGRect(x: rect.minX + leadingInset, y: rect.minY, width: width, height: rect.height)
        return Capsule().path(in: body)
    }
}

extension View {
    // the single glass chain every bar capsule goes through, strictly in this order. inner = the edges
    // that face a neighbouring capsule: they get half the resting gap as padding, + the glass reaches into
    // it by `reach` (0 at rest). the interaction shape stays at the resting capsule, so the 10 pt gap
    // always passes clicks + drags thru to the window
    func liquidCapsule(_ glass: Glass, slot: BarSlot, in ns: Namespace.ID, inner: Edge.Set, reach: CGFloat,
                       transition: GlassEffectTransition = .materialize) -> some View {
        let half = StageCoordinator.restGap / 2
        return padding(inner, half)
            .glassEffect(glass, in: ReachCapsule(inner: inner, inset: half - reach))
            .glassEffectID(slot, in: ns)
            .glassEffectTransition(transition)
            .contentShape(.interaction, ReachCapsule(inner: inner, inset: half))
    }
}

struct UnifiedTopBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stage: StageCoordinator
    let layout: StageLayout

    // pill height, the hud centres the bar on the traffic lights w/ it
    static let height: CGFloat = 34

    @Namespace private var barNS
    @State private var formatPickerShown = false
    @State private var volumeShown = false
    @State private var toolsShown = false

    var body: some View {
        let isLive = stage.isLive
        // stays true across standby <-> live (the coordinator wakes the hud before it morphs), so the
        // shared capsules persist thru the morph. only the live hud's auto hide unmounts them
        let barVisible = !isLive || model.hud.isVisible
        let liveShown = isLive && model.hud.isVisible
        let anyPopoverOpen = formatPickerShown || volumeShown || toolsShown
        // 4 pt at rest (the 10 pt gap never blends, even on a hover / press bounce), 9 pt while a stage
        // morph is liquid, so the split's neck holds until the glass edges are 9 pt apart
        GlassEffectContainer(spacing: stage.liquidBlend ? 9 : 4) {
            HStack(spacing: 0) {
                leadingGroup(isLive: isLive, barVisible: barVisible)
                    .onHover { model.hud.setHovering(.topBar, $0) }

                Spacer(minLength: StageCoordinator.restGap)

                trailingGroup(isLive: isLive, barVisible: barVisible)
                    .fixedSize()
                    // shader velvet only follows the standby layout, so it holds rock still thru the iris.
                    // the group's outer edges carry no padding, so this is exactly the visible glass span
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StageLayout.space)) } action: { rect in
                        if !stage.isLive { layout.dockRect = rect }
                    }
                    .onHover { model.hud.setHovering(.topBarControls, $0) }
            }
        }
        .environment(\.colorScheme, .dark)
        .animation(.smooth(duration: 0.35), value: model.hardware.elgatoStudioRunning)
        .animation(.smooth(duration: 0.35), value: model.capture.active?.format.isCompressed == true)
        .animation(.smooth(duration: 0.35), value: model.hardware.isDevicePresent)
        // any of the three menus keeps the hud up while it's open (adjusting volume, picking a format, tools)
        .onChange(of: anyPopoverOpen) { _, open in
            model.hud.popoverOpen = open
        }
        // the live capsules leave the hierarchy (or go back to standby) when the hud hides or standby takes
        // over, never leave a popover binding armed behind them
        .onChange(of: liveShown) { _, shown in
            if !shown { closePopovers() }
        }
        .onChange(of: model.hud.popoverDismissal) { _, _ in
            closePopovers()
        }
    }

    private func closePopovers() {
        if formatPickerShown { formatPickerShown = false }
        if volumeShown { volumeShown = false }
        if toolsShown { toolsShown = false }
    }

    // the playback droplet buds out of (+ retracts into) the source capsule's seed while a stage transition
    // is in flight, otherwise its glass materializes (reduce motion: never a shape morph)
    private var dropletTransition: GlassEffectTransition {
        stage.morphInFlight && !reduceMotion ? .matchedGeometry : .materialize
    }

    // live auto hide / show: the glass materializes while the capsule drifts 12 pt up out of the way.
    // during a stage morph (and under reduce motion) the glass transition alone carries it, never an
    // opacity fade fighting the liquid glass morph
    private var liveTransition: AnyTransition {
        stage.morphInFlight || reduceMotion ? .identity : .offset(y: -12).combined(with: .opacity)
    }

    // both standby extras at once won't fit at the 820 pt min width, so they drop to icon only (the label
    // stays as the tooltip + accessibility label)
    private var standbyCrowded: Bool {
        stage.presented.reason == .permission && model.hardware.elgatoStudioRunning
    }

    // MARK: leading: status, studio, mjpeg

    @ViewBuilder
    private func leadingGroup(isLive: Bool, barVisible: Bool) -> some View {
        let acceptsInput = model.hud.acceptsInput
        let reach = stage.barReach
        let studioShown = barVisible && model.hardware.elgatoStudioRunning
        let mjpeg: ActiveCaptureInfo? = isLive && barVisible
            ? model.capture.active.flatMap { $0.format.isCompressed ? $0 : nil } : nil
        HStack(spacing: 0) {
            if barVisible {
                let frozen = isLive && model.isFrozen
                StatusMorphCapsule(isLive: isLive)
                    // measured before the inner padding, so the velvet sits under the visible capsule
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StageLayout.space)) } action: { rect in
                        if !stage.isLive { layout.pillRect = rect }
                    }
                    // a faint ice wash while frozen, read only so never interactive
                    .liquidCapsule(frozen ? HUDGlass.panel.tint(HUDGlass.iceCyan.opacity(0.16)) : HUDGlass.panel,
                                   slot: .status, in: barNS,
                                   inner: studioShown || mjpeg != nil ? .trailing : [], reach: reach)
                    .animation(.smooth(duration: 0.22), value: frozen)
                    // the only thing on the bar that's allowed to give up width on a narrow window
                    .layoutPriority(-1)
                    .transition(liveTransition)
            }

            if studioShown {
                MorphSlot(live: isLive, anchor: .leading) {
                    StandbyGlassActionButton(title: "Quit Elgato Studio", symbol: "xmark.app", symbolTint: HUDGlass.warmGold,
                                             iconOnly: standbyCrowded) {
                        model.quitElgatoStudio()
                    }
                } live: {
                    StudioConflictPill { model.quitElgatoStudio() }
                        .allowsHitTesting(acceptsInput)
                }
                .mask(SoftCapsuleEdgeMask(inset: 0, fade: 3))
                .liquidCapsule(isLive ? HUDGlass.warning.interactive() : HUDGlass.panel.interactive(),
                               slot: .studio, in: barNS,
                               inner: mjpeg != nil ? [.leading, .trailing] : .leading, reach: reach)
                .transition(liveTransition)
            }

            if let mjpeg {
                CompressedFormatPill(info: mjpeg)
                    .liquidCapsule(mjpeg.isFormatOverridden ? HUDGlass.alert : HUDGlass.panel,
                                   slot: .mjpeg, in: barNS, inner: .leading, reach: reach)
                    .transition(liveTransition)
            }
        }
    }

    // MARK: trailing: privacy, playback, source, tools

    @ViewBuilder
    private func trailingGroup(isLive: Bool, barVisible: Bool) -> some View {
        let acceptsInput = model.hud.acceptsInput
        let reach = stage.barReach
        let half = StageCoordinator.restGap / 2
        let privacyShown = !isLive && stage.presented.reason == .permission
        let playbackShown = isLive && barVisible
        let sourceInner: Edge.Set = privacyShown || playbackShown ? [.leading, .trailing] : .trailing
        HStack(spacing: 0) {
            if privacyShown {
                StandbyGlassActionButton(title: "Privacy Settings", symbol: "gear", symbolTint: HUDInk.standbyGlyph,
                                         iconOnly: standbyCrowded) {
                    model.openPrivacySettings()
                }
                .liquidCapsule(HUDGlass.panel.interactive(), slot: .privacy, in: barNS, inner: .trailing, reach: reach)
                .transition(.identity)
            }

            if playbackShown {
                // buds off the source capsule's leading edge (its playback seed) on connect as bare glass, its
                // controls crystallize once it's out. on disconnect they dissolve first, then the bare droplet
                // retracts back in
                let contentVisible = stage.dropletContentVisible
                PlaybackAudioCapsule(volumeShown: $volumeShown)
                    .opacity(contentVisible ? 1 : 0)
                    .blur(radius: contentVisible ? 0 : 2)
                    .liquidCapsule(HUDGlass.panel.interactive(), slot: .playback, in: barNS, inner: .trailing,
                                   reach: reach, transition: dropletTransition)
                    .allowsHitTesting(acceptsInput && contentVisible)
                    .transition(liveTransition)
            }

            if barVisible {
                MorphSlot(live: isLive, anchor: .center) {
                    DisplayEDRPill(supportsHDR: model.display.supportsHDR, potentialHeadroom: model.display.potentialHeadroom)
                } live: {
                    SourceFormatCapsule(formatPickerShown: $formatPickerShown)
                        .allowsHitTesting(acceptsInput)
                }
                .mask(SoftCapsuleEdgeMask(inset: 1, fade: 8))
                // interactive in both states, so the glass never rebuilds mid morph (the standby pill
                // inside isn't a button: MorphSlot only lets the live side take hits)
                .liquidCapsule(isLive ? SourceFormatCapsule.glass(for: model) : HUDGlass.panel.interactive(),
                               slot: .source, in: barNS, inner: sourceInner, reach: reach)
                // the playback droplet seed: an empty 34 pt glass cap tucked under the source capsule's
                // leading end (it blends into the capsule, invisible at rest), the matched partner the live
                // playback capsule buds out of + retracts back into
                .background(alignment: .leading) {
                    if !isLive {
                        Capsule()
                            .fill(.clear)
                            .frame(width: UnifiedTopBar.height, height: UnifiedTopBar.height)
                            .glassEffect(HUDGlass.panel, in: .capsule)
                            .glassEffectID(BarSlot.playback, in: barNS)
                            .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
                            .padding(.leading, sourceInner.contains(.leading) ? half : 0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .animation(.smooth(duration: 0.22), value: SourceFormatCapsule.isRawHDR(model))
                .animation(.smooth(duration: 0.22), value: SourceFormatCapsule.isOverridden(model))
                .transition(liveTransition)
            }

            if barVisible {
                // right edge glued to the window margin, the glass shifts ice accent <-> obsidian
                MorphSlot(live: isLive, anchor: .trailing) {
                    StandbyGlassActionButton(title: "Reconnect", symbol: "arrow.clockwise", symbolTint: HUDGlass.iceCyan,
                                             prominent: true, spinsSymbol: true) {
                        model.reconnect()
                    }
                } live: {
                    ToolsWindowCapsule(toolsShown: $toolsShown)
                        .allowsHitTesting(acceptsInput)
                }
                .mask(SoftCapsuleEdgeMask(inset: 0, fade: 3))
                .liquidCapsule(isLive ? HUDGlass.panel.interactive() : HUDGlass.cyanAccent.interactive(),
                               slot: .tools, in: barNS, inner: .leading, reach: reach)
                .transition(liveTransition)
            }
        }
    }
}

// MARK: - status capsule

// [ PrismHDR | ⌁ Elgato 4K X · ⌁ No HDMI ] <-> [ ☀ HDR10 | PS5 · 4K 59.9Hz · 60 fps ]: one persistent read
// only capsule w/ identical metrics in both states. the brand + signal badge share a slot reserved at the
// wider of the two, so the divider never moves, both pinned at x = 14 pt. the hardware link + telemetry
// share the second slot, pinned to the divider, its width stretching between them. state rides on the sf
// symbol tints, never on status dots
struct StatusMorphCapsule: View {
    @Environment(AppModel.self) private var model
    let isLive: Bool

    var body: some View {
        let frozen = model.isFrozen
        HStack(spacing: 10) {
            MorphSlot(live: isLive, anchor: .leading, reserveMax: true) {
                Text("PrismHDR")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HUDInk.primary)
                    .fixedSize()
            } live: {
                SignalBadge(kind: model.hdrBadge)
            }

            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 14)

            MorphSlot(live: isLive, anchor: .leading) {
                StandbyHardwareStatus()
            } live: {
                TelemetryReadout(source: model.sourceTelemetryLabel, performance: model.performance, frozen: frozen)
            }
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .layoutPriority(-1)
        }
        .padding(.horizontal, 14)
        .frame(height: UnifiedTopBar.height)
        // wider outgoing ink fades softly inside the contracting capsule (content only, never the glass)
        .mask(SoftCapsuleEdgeMask())
        // read only, but it owns its clicks: a click on the capsule never falls thru to the window
        // interaction view underneath (no stray drag / double click fullscreen)
        .contentShape(.capsule)
        .onTapGesture {}
        .help(isLive ? tooltip : "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isLive ? liveAccessibility(frozen: frozen) : StandbyHardwareStatus.accessibility(model))
    }

    private func liveAccessibility(frozen: Bool) -> String {
        let kind = model.hdrBadge
        let rate = frozen ? "frozen" : String(format: "%.0f frames per second", model.performance.captureFPS.rounded())
        return "Signal \(kind.label), \(model.sourceTelemetryLabel), \(rate)"
    }

    private var tooltip: String {
        let kind = model.hdrBadge
        let performance = model.performance
        let mode = kind == .hdr10 ? "Raw HDR10 (ST.2084 PQ, BT.2020) going straight into EDR"
            : kind == .hlg ? "Hybrid Log-Gamma HDR" : "Standard dynamic range"
        let perf = String(format: "capture %.1f fps (from the card) • presented %.1f fps (on screen) • %d capture drops • %d renderer skips (%d superseded, %d skipped vsyncs) • gpu %.2f ms • capture → glass %.1f ms • EDR %.1f×",
                          performance.captureFPS, performance.renderFPS, performance.captureDrops, performance.rendererSkips,
                          performance.superseded, performance.skippedPresents, performance.gpuMilliseconds,
                          performance.latencyMilliseconds, model.effectiveHeadroom)
        return "\(mode)\n\(perf)"
    }
}

// MARK: - signal + telemetry

// [ ☀ HDR10 ]: the mode glyph carries the state (gold sun for hdr10, ice sparkles for hlg, a quiet half
// disc for sdr), no status dots
struct SignalBadge: View {
    let kind: HDRBadgeKind

    var body: some View {
        Label {
            Text(kind.label)
                .font(.system(size: 12, weight: .semibold))
                .tracking(0.35)
                .foregroundStyle(kind.isHDR ? HUDInk.primary : HUDInk.metric)
                .contentTransition(.interpolate)
        } icon: {
            Image(systemName: kind.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(glyphTint)
                .contentTransition(.symbolEffect(.replace))
        }
        .labelStyle(TightLabelStyle(spacing: 5))
        .fixedSize()
        .animation(.smooth(duration: 0.35), value: kind)
    }

    private var glyphTint: Color {
        switch kind {
        case .hdr10: HUDGlass.warmGold
        case .hlg: HUDGlass.iceCyan
        case .sdr: HUDInk.secondary
        }
    }
}

// PS5 · 4K 59.9Hz · 60 fps: frozen swaps the fps for an ice "frozen", real card drops get a gold count.
// gpu time, presented fps, latency, edr + renderer skips live in the capsule's tooltip (and in
// calibration's signal diagnostics) so the bar itself stays calm. font comes from the status capsule
struct TelemetryReadout: View {
    let source: String
    let performance: PerformanceSample
    let frozen: Bool

    var body: some View {
        HStack(spacing: 0) {
            if !source.isEmpty {
                Text(source + " · ")
                    .foregroundStyle(HUDInk.metric)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
            rateReadout
                .fixedSize()
        }
    }

    @ViewBuilder private var rateReadout: some View {
        HStack(spacing: 0) {
            if frozen {
                Label {
                    Text("Frozen")
                        .fontWeight(.semibold)
                        .foregroundStyle(HUDGlass.iceCyanInk)
                } icon: {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(HUDGlass.iceCyan)
                }
                .labelStyle(TightLabelStyle(spacing: 4))
            } else {
                Text(String(format: "%.0f fps", performance.captureFPS.rounded()))
                    .fontWeight(.semibold)
                    .foregroundStyle(HUDInk.primary)
            }
            // only the card / driver's real drops earn a badge, renderer skips live in the tooltip + panel
            if performance.captureDrops > 0 {
                Text(" · ")
                    .foregroundStyle(.white.opacity(0.32))
                Text("\(performance.captureDrops) drop\(performance.captureDrops == 1 ? "" : "s")")
                    .fontWeight(.semibold)
                    .foregroundStyle(HUDGlass.warmGold)
            }
        }
    }
}

// glyph + text w/ a fixed gap, centred on each other (the stock label style spaces too loosely in a pill)
struct TightLabelStyle: LabelStyle {
    var spacing: CGFloat = 5

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: spacing) {
            configuration.icon
            configuration.title
        }
    }
}

// MARK: - compressed capture warning

// the card is really streaming mjpeg: red tinted alert only when the card switched behind our back,
// quiet obsidian badge when the user intentionally chose mjpeg (e.g. for 4k 60 / 120). the glass (alert /
// panel) comes from UnifiedTopBar
struct CompressedFormatPill: View {
    let info: ActiveCaptureInfo

    var body: some View {
        let unexpected = info.isFormatOverridden
        let res = HDMITimingInfo.resolutionLabel(width: info.format.width, height: info.format.height)
        let fps = HDMITimingInfo.formatRefresh(info.frameRate)
        HStack(spacing: 5) {
            if unexpected {
                Image(systemName: "exclamationmark.octagon.fill")
            }
            Text("MJPEG")
                .fontWeight(unexpected ? .bold : .semibold)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(unexpected ? HUDInk.primary : HUDInk.metric)
        .padding(.horizontal, 12)
        .frame(height: UnifiedTopBar.height)
        .contentShape(.capsule)
        .onTapGesture {}
        .fixedSize()
        .help(unexpected
              ? "The card switched itself to compressed \(res) \(fps) MJPEG instead of \(info.requestedFormat.label). Pick an uncompressed format in the format menu"
              : "Capturing \(res) \(fps) MJPEG (compressed): full resolution + frame rate over Mac USB, with light JPEG compression in very dark gradients")
        .accessibilityLabel(unexpected ? "Unexpected compressed MJPEG capture" : "Compressed MJPEG capture")
    }
}

// MARK: - elgato studio warning

struct StudioConflictPill: View {
    let quit: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(HUDGlass.warmGold)
            Text("Elgato Studio")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HUDInk.primary)
                .lineLimit(1)
            // flat crisp white capsule on top of the glass (content, not a second glass layer), sprung on press
            Button(action: quit) {
                Text("Quit It")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.043, green: 0.047, blue: 0.063))
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.white.opacity(0.92)))
                    .contentShape(.capsule)
            }
            .buttonStyle(ToolbarPressStyle())
            .accessibilityLabel("Quit Elgato Studio")
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .frame(height: UnifiedTopBar.height)
        .fixedSize()
        .help("Elgato Studio is running. It shares the card's control channel and can flip HDR settings behind PrismHDR's back, so PrismHDR stops its automatic card writes while it runs")
    }
}

// MARK: - standby capsules

// ⌁ Elgato 4K X · ⌁ No HDMI: the standby half of the status capsule, the live hardware link. state rides
// on the sf symbol tints, never on status dots
struct StandbyHardwareStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hardware = model.hardware
        let present = hardware.isDevicePresent
        let hdmiConnected = hardware.signal.cableConnected == true
        HStack(spacing: 0) {
            statusItem(present ? "Elgato 4K X" : "4K X not found", symbol: "cable.connector", live: present)
            if present {
                Text(" · ")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.32))
                statusItem(hdmiConnected ? "HDMI" : "No HDMI", symbol: "cable.connector.horizontal", live: hdmiConnected)
            }
        }
    }

    private func statusItem(_ text: String, symbol: String, live: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(live ? HUDGlass.iceCyan : HUDInk.standbyGlyph)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDInk.standbyStatus)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    static func accessibility(_ model: AppModel) -> String {
        let hardware = model.hardware
        guard hardware.isDevicePresent else { return "PrismHDR, Elgato 4K X not found" }
        let hdmiConnected = hardware.signal.cableConnected == true
        return "PrismHDR, Elgato 4K X connected, \(hdmiConnected ? "HDMI connected" : "no HDMI signal")"
    }
}

// [ ✦ EDR 16.0× ]: read only, ice sparkles when the display has real edr headroom, quiet silver on sdr.
// .regular glass from the bar (not .clear) so the label never rides a bright curtain
struct DisplayEDRPill: View {
    let supportsHDR: Bool
    let potentialHeadroom: Double

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles.tv")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(supportsHDR ? HUDGlass.iceCyan : HUDInk.standbyGlyph)
            Text(supportsHDR ? String(format: "EDR %.1f×", potentialHeadroom) : "SDR Display")
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HUDInk.standbyStatus)
                .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .frame(height: UnifiedTopBar.height)
        .contentShape(.capsule)
        .onTapGesture {}
        .help(supportsHDR ? String(format: "Display EDR headroom: up to %.1f× SDR white", potentialHeadroom) : "This display has no EDR headroom, HDR is tone mapped to SDR")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(supportsHDR ? String(format: "Display EDR %.1f times headroom", potentialHeadroom) : "SDR display")
    }
}

// a 34 pt standby action. its interactive obsidian liquid glass (elastic press bounce + pointer following
// specular, ice tinted when prominent) comes from the bar's persistent capsule. plain button style so the glass itself is the
// only chrome, never glass on glass
struct StandbyGlassActionButton: View {
    let title: String
    let symbol: String
    let symbolTint: Color
    var prominent = false
    var spinsSymbol = false
    var iconOnly = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinCount = 0

    var body: some View {
        Button {
            if spinsSymbol { spinCount += 1 }
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: prominent ? .semibold : .medium))
                    .foregroundStyle(symbolTint)
                    .rotationEffect(.degrees(reduceMotion ? 0 : Double(spinCount) * 360))
                    .animation(.spring(response: 0.48, dampingFraction: 0.72), value: spinCount)
                if !iconOnly {
                    Text(title)
                        .font(.system(size: prominent ? 12.5 : 12, weight: prominent ? .semibold : .medium))
                        .foregroundStyle(HUDInk.primary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, iconOnly ? 0 : (prominent ? 15 : 14))
            .frame(minWidth: UnifiedTopBar.height)
            .frame(height: UnifiedTopBar.height)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}
