import PrismHDRCore
import SwiftUI

// the live capsules of the unified top bar's trailing group: playback + audio, source + hdr, tools +
// window, + the MorphSlot primitives that let one persistent capsule carry both its standby + live ink.
// every menu is a native popover that drops down below its capsule so it never covers the bar. none of
// these apply their own glass: UnifiedTopBar wraps each slot in its liquidCapsule chain (.glassEffect ->
// .glassEffectID -> .glassEffectTransition), inside the one GlassEffectContainer

enum ToolbarStyle {
    static let pillHeight: CGFloat = 34 // = UnifiedTopBar.height
    // 3 pt top + bottom margin inside the 34 pt capsule = an exact concentric fit
    static let clusterButton: CGFloat = 28
}

// MARK: - morph slots

// where both inks of a MorphSlot are pinned while its width stretches between them
enum SlotAnchor {
    case leading, center, trailing
}

// lays the standby + live children out at their own natural width (capped to the proposal) + reports a
// width lerped between them by progress (or the wider one, reserveMax, so whatever follows never moves).
// both are pinned to the anchor, so nothing slides or scales: the outgoing ink just overflows the
// contracting slot (SoftCapsuleEdgeMask fades it) while the incoming one is already in its final spot
struct MorphSlotLayout: Layout {
    var progress: Double
    var anchor: SlotAnchor
    var reserveMax: Bool

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    private func widths(_ subviews: Subviews, cap: CGFloat?) -> [CGFloat] {
        subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified).width
            return min(ideal, cap ?? .infinity)
        }
    }

    private func slotWidth(_ widths: [CGFloat]) -> CGFloat {
        guard let standby = widths.first else { return 0 }
        let live = widths.count > 1 ? widths[1] : standby
        if reserveMax { return max(standby, live) }
        return max(standby + (live - standby) * CGFloat(progress), 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = widths(subviews, cap: proposal.width)
        var height: CGFloat = 0
        for (subview, width) in zip(subviews, w) {
            height = max(height, subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
        }
        return CGSize(width: slotWidth(w), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = widths(subviews, cap: proposal.width)
        for (subview, width) in zip(subviews, w) {
            let x: CGFloat
            let unit: UnitPoint
            switch anchor {
            case .leading:
                x = bounds.minX
                unit = .leading
            case .center:
                x = bounds.midX
                unit = .center
            case .trailing:
                x = bounds.maxX
                unit = .trailing
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: unit,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}

// an ink's visibility in a morph: fast out, late in (smoothstep 0.40 ... 0.95), so the outgoing ink has
// cleared before the incoming one reads (never double text), w/ a transient 2.5 pt defocus that's exactly
// 0 at rest
struct MorphFade: ViewModifier, Animatable {
    var visibility: Double

    nonisolated var animatableData: Double {
        get { visibility }
        set { visibility = newValue }
    }

    func body(content: Content) -> some View {
        let v = min(max((visibility - 0.40) / (0.95 - 0.40), 0), 1)
        let o = v * v * (3 - 2 * v)
        content
            .opacity(o)
            .blur(radius: o >= 1 || o <= 0 ? 0 : 2.5 * (1 - o))
    }
}

// one persistent slot holding a standby + a live ink: the width stretches + the inks crossfade in place
// (driven by the stage animation that flips `live`). only the side that's showing takes hits + is read
// by voiceover
struct MorphSlot<S: View, L: View>: View {
    let live: Bool
    var anchor: SlotAnchor = .leading
    var reserveMax = false
    let standbyContent: S
    let liveContent: L

    init(live: Bool, anchor: SlotAnchor = .leading, reserveMax: Bool = false,
         @ViewBuilder standby: () -> S, @ViewBuilder live liveBuilder: () -> L) {
        self.live = live
        self.anchor = anchor
        self.reserveMax = reserveMax
        self.standbyContent = standby()
        self.liveContent = liveBuilder()
    }

    var body: some View {
        let progress = live ? 1.0 : 0.0
        MorphSlotLayout(progress: progress, anchor: anchor, reserveMax: reserveMax) {
            standbyContent
                .modifier(MorphFade(visibility: 1 - progress))
                .allowsHitTesting(!live)
                .accessibilityHidden(live)
            liveContent
                .modifier(MorphFade(visibility: progress))
                .allowsHitTesting(live)
                .accessibilityHidden(!live)
        }
    }
}

// a soft horizontal edge fade for a capsule's content (never its glass): fully clear for `inset` pt, then
// a `fade` pt ramp, solid inside. sized to stay within the capsule's own padding, so resting content is
// never touched, only a wider outgoing ink overflowing a contracting capsule
struct SoftCapsuleEdgeMask: View {
    var inset: CGFloat = 2
    var fade: CGFloat = 10

    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
        }
        .padding(.horizontal, inset)
    }
}

// MARK: - 1. playback + audio capsule

// [ ⏸ | 🔊 ▮▮ 85% ⌄ ]: freeze goes ice cyan while frozen, mute reads as caution (gold), never a cyan tool
struct PlaybackAudioCapsule: View {
    @Environment(AppModel.self) private var model
    @Binding var volumeShown: Bool
    @State private var hoveringVolume = false

    var body: some View {
        let audio = model.audio
        let frozen = model.isFrozen
        ToolbarCluster {
            ToolbarClusterButton(symbol: frozen ? "play.fill" : "pause.fill",
                                 help: frozen ? "Resume live (Space)" : "Freeze frame (Space)",
                                 isActive: frozen) {
                model.toggleFreeze()
            }

            ToolbarDivider()

            ToolbarClusterButton(symbol: muteSymbol,
                                 help: audio.isMuted ? "Unmute (M)" : "Mute (M)",
                                 isActive: audio.isMuted,
                                 activeTint: HUDGlass.warmGold) {
                model.toggleMute()
            }

            Button {
                volumeShown.toggle()
            } label: {
                HStack(spacing: 5) {
                    // a muted (or hidden) meter is just flat bars, no point redrawing glass for it
                    AudioLevelBars(levels: audio.isMuted ? .silent : audio.levels, muted: audio.isMuted, compact: true)
                    Text(audio.isMuted ? "Muted" : String(format: "%.0f%%", audio.volume * 100))
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HUDInk.metric)
                        .contentTransition(.numericText())
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(HUDInk.secondary)
                        .rotationEffect(.degrees(volumeShown ? 180 : 0))
                }
                .padding(.horizontal, 8)
                .frame(height: ToolbarStyle.clusterButton)
                .background(Capsule().fill(Color.white.opacity(hoveringVolume || volumeShown ? 0.10 : 0)))
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .onHover { hoveringVolume = $0 }
            .animation(.smooth(duration: 0.18), value: hoveringVolume)
            .animation(.smooth(duration: 0.25), value: volumeShown)
            .help("Volume")
            .accessibilityLabel("Volume")
            .accessibilityValue(audio.isMuted ? "muted" : String(format: "%.0f percent", audio.volume * 100))
            // native popover dropping down below the bar, it can never cover a toolbar button
            .popover(isPresented: $volumeShown, arrowEdge: .bottom) {
                VolumePopover()
            }
        }
        .help(audioHelp)
    }

    private var muteSymbol: String {
        let audio = model.audio
        if audio.isMuted || audio.volume <= 0.001 { return "speaker.slash.fill" }
        if audio.volume < 0.34 { return "speaker.wave.1.fill" }
        if audio.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private var audioHelp: String {
        switch model.audio.status {
        case .running: "HDMI audio from \(model.audio.deviceName ?? "capture card")"
        case .noDevice: "No audio interface belongs to this capture device, so nothing is routed to your speakers"
        case .permissionDenied: "Microphone access denied"
        case .failed(let message): message
        case .idle: "Audio idle"
        }
    }
}

// MARK: - 2. source + hdr capsule

// [ 1440p 59.9 NV12 ⌄ ] / [ Auto · 1440p 59.9 ⌄ ]: ice tinted while raw hdr10 streams, red tinted (+ the
// octagon) only when the card swapped formats behind our back. opens the unified source + format menu
struct SourceFormatCapsule: View {
    @Environment(AppModel.self) private var model
    @Binding var formatPickerShown: Bool

    var body: some View {
        let overridden = Self.isOverridden(model)
        let rawHDR = Self.isRawHDR(model)

        Button {
            formatPickerShown.toggle()
        } label: {
            HStack(spacing: 6) {
                if overridden {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .symbolRenderingMode(.multicolor)
                        .transition(.scale.combined(with: .opacity))
                }
                Text(formatButtonLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(HUDInk.secondary)
                    .rotationEffect(.degrees(formatPickerShown ? 180 : 0))
            }
            .padding(.horizontal, 13)
            .frame(height: ToolbarStyle.pillHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .animation(.smooth(duration: 0.25), value: formatPickerShown)
        .animation(.smooth(duration: 0.22), value: rawHDR)
        .animation(.smooth(duration: 0.22), value: overridden)
        .help(helpText(rawHDR: rawHDR, overridden: overridden))
        .accessibilityLabel("Capture format and card tone mapping")
        .accessibilityValue(formatButtonLabel + (rawHDR ? ", raw HDR10" : ""))
        .popover(isPresented: $formatPickerShown, arrowEdge: .bottom) {
            SourceAndFormatPopover()
        }
    }

    static func isOverridden(_ model: AppModel) -> Bool {
        model.capture.active?.isFormatOverridden == true
    }

    static func isRawHDR(_ model: AppModel) -> Bool {
        if model.isDemoMode { return model.demoConnected }
        let hardware = model.hardware
        return hardware.isDevicePresent && hardware.matchesSelectedCapture && !hardware.effectiveCardToneMapping
    }

    // red tinted when the card swapped formats behind our back, ice while raw hdr10 streams, else obsidian
    static func glass(for model: AppModel) -> Glass {
        let base = isOverridden(model) ? HUDGlass.alert : (isRawHDR(model) ? HUDGlass.cyanAccent : HUDGlass.panel)
        return base.interactive()
    }

    private var formatButtonLabel: String {
        if model.isDemoMode { return "Auto · 4K 60" }
        guard let active = model.capture.active else { return "No Device" }
        let format = active.format
        let res = HDMITimingInfo.resolutionLabel(width: format.width, height: format.height)
        let fps = formatCompactFPS(active.frameRate)
        if model.capture.formatSelectionID == nil { return "Auto · \(res) \(fps)" }
        return format.isCompressedSource ? "\(res) \(fps) MJPEG" : "\(res) \(fps)"
    }

    private func helpText(rawHDR: Bool, overridden: Bool) -> String {
        if overridden { return "The card switched formats on its own. Click to pick a capture format + card tone mapping" }
        return rawHDR ? "Capture format + card tone mapping (raw HDR10 passthrough right now)"
                      : "Capture format + card tone mapping"
    }
}

// MARK: - 3. tools + window capsule

// [ ⚙︎ ⋯ ⤢ ]: calibration drawer, the tools menu (lit while split / heatmap / pin is on), full screen
struct ToolsWindowCapsule: View {
    @Environment(AppModel.self) private var model
    @Binding var toolsShown: Bool

    var body: some View {
        let settings = model.settings
        let toolActive = settings.splitCompare || settings.falseColorHeatmap || settings.alwaysOnTop
        ToolbarCluster {
            ToolbarClusterButton(symbol: model.hud.calibrationOpen ? "slider.horizontal.below.square.filled.and.square" : "slider.horizontal.3",
                                 help: "Calibration (I)",
                                 isActive: model.hud.calibrationOpen) {
                model.toggleCalibration()
            }

            ToolbarClusterButton(symbol: "ellipsis",
                                 help: "More tools",
                                 isActive: toolActive || toolsShown) {
                toolsShown.toggle()
            }
            .popover(isPresented: $toolsShown, arrowEdge: .bottom) {
                ToolsMenuPopover(shown: $toolsShown)
            }

            ToolbarClusterButton(symbol: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 help: model.isFullScreen ? "Exit full screen (F)" : "Full screen (F)") {
                model.toggleFullScreen()
            }
        }
    }
}

// MARK: - pieces

// the layout of one interactive obsidian glass capsule around a group of plain buttons. the glass itself
// (HUDGlass.panel.interactive(): native hover specular + press bounce) comes from UnifiedTopBar, the
// buttons inside stay flat
struct ToolbarCluster<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) {
            content
        }
        .padding(.horizontal, 3)
        .frame(height: ToolbarStyle.pillHeight)
    }
}

// hairline vertical separator inside a multi-section glass cluster
private struct ToolbarDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 3)
    }
}

// tactile press physics for plain buttons sitting on glass: a quick sprung squish on press. no hover
// lift, the outer liquid glass already gives native hover specular, so icons never jitter. pure scale
// (no layout change), so neighbours + the capsule never move
struct ToolbarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.90 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

// a plain circular sf symbol button inside a ToolbarCluster: soft hover wash, flat apple native active
// state (tinted icon on a faint tinted disc, zero stroke, zero glow), spring squish on press (never glass
// on glass)
struct ToolbarClusterButton: View {
    let symbol: String
    let help: String
    var isActive = false
    var activeTint: Color = HUDGlass.iceCyan
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isActive ? activeTint : (hovering ? HUDInk.primary : Color.white.opacity(0.86)))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: ToolbarStyle.clusterButton, height: ToolbarStyle.clusterButton)
                .background(Circle().fill(isActive ? activeTint.opacity(0.16) : Color.white.opacity(hovering ? 0.10 : 0)))
                .contentShape(.circle)
        }
        .buttonStyle(ToolbarPressStyle())
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.18), value: hovering)
        .animation(.smooth(duration: 0.22), value: isActive)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - tools menu popover

// a crisp dark menu: tactile hover rows, ice checkmarks for what's on, right aligned shortcut hints.
// toggles stay open so you can flip a couple in a row, one shot actions close it
private struct ToolsMenuPopover: View {
    @Environment(AppModel.self) private var model
    @Binding var shown: Bool

    var body: some View {
        let settings = model.settings
        VStack(alignment: .leading, spacing: 2) {
            ToolsMenuRow(symbol: "rectangle.split.2x1", title: "Split Compare", shortcut: "⌘1",
                         checked: settings.splitCompare) {
                model.toggleSplitCompare()
            }
            ToolsMenuRow(symbol: "thermometer.sun.fill", title: "Heatmap", shortcut: "⌘2",
                         checked: settings.falseColorHeatmap) {
                model.toggleHeatmap()
            }
            ToolsMenuRow(symbol: "camera.aperture", title: "HDR Snapshot", shortcut: "⌘S") {
                shown = false
                model.takeSnapshot()
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)

            ToolsMenuRow(symbol: settings.alwaysOnTop ? "pin.fill" : "pin", title: "Always on Top", shortcut: "⌘T",
                         checked: settings.alwaysOnTop) {
                model.toggleAlwaysOnTop()
            }
            ToolsMenuRow(symbol: "arrow.clockwise", title: "Reconnect", shortcut: "⌘R") {
                shown = false
                model.reconnect()
            }
        }
        .padding(6)
        .frame(width: 216)
        .tint(HUDGlass.iceCyan)
        // dark locked like the rest of the hud: the preference darkens the popover's own chrome too
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }
}

private struct ToolsMenuRow: View {
    let symbol: String
    let title: String
    let shortcut: String
    var checked: Bool? = nil
    let action: () -> Void

    private static let shape = ConcentricRectangle(corners: .concentric(minimum: 8), isUniform: true)

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(checked == true ? HUDGlass.iceCyan : HUDInk.metric)
                    .frame(width: 18)
                    .contentTransition(.symbolEffect(.replace))
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if checked == true {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(HUDGlass.iceCyan)
                        .transition(.scale.combined(with: .opacity))
                }
                Text(shortcut)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HUDInk.secondary)
                    .frame(minWidth: 24, alignment: .trailing)
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .contentShape(Self.shape)
            .background(Self.shape.fill(Color.white.opacity(hovering ? 0.08 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.14), value: hovering)
        .animation(.smooth(duration: 0.2), value: checked)
        .help("\(title) (\(shortcut))")
        .accessibilityLabel(title)
        .accessibilityAddTraits(checked == true ? .isSelected : [])
    }
}

// MARK: - volume popover + level meter

private struct VolumePopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var audio = model.audio
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.audio.deviceName ?? "Volume")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)
                Spacer()
                Text(audio.isMuted ? "Muted" : String(format: "%.0f%%", audio.volume * 100))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HUDInk.secondary)
                    .contentTransition(.numericText())
            }
            HStack(spacing: 10) {
                Button {
                    model.toggleMute()
                } label: {
                    Image(systemName: audio.isMuted ? "speaker.slash.fill" : "speaker.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(audio.isMuted ? HUDGlass.warmGold : HUDInk.primary)
                        .frame(width: 16)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(ToolbarPressStyle())
                .help(audio.isMuted ? "Unmute (M)" : "Mute (M)")
                Slider(value: Binding(get: { audio.volume }, set: { value in
                    audio.volume = value
                    // dragging the level up means you want to hear it
                    if audio.isMuted && value > 0.001 { audio.isMuted = false }
                }), in: 0...1) { editing in
                    model.hud.setDragging(editing)
                }
                .tint(HUDGlass.iceCyan)
                // regular, so every slider in the app matches the inspector's 1:1
                .controlSize(.regular)
                .accessibilityLabel("Volume")
                .accessibilityValue(String(format: "%.0f percent", audio.volume * 100))
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDInk.secondary)
            }
        }
        .padding(14)
        .frame(width: 248)
        .tint(HUDGlass.iceCyan)
        // dark locked like the rest of the hud: the preference darkens the popover's own chrome too
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }
}

// animated stereo rms bars w/ a peak tick, driven by the 30 hz meter pull
struct AudioLevelBars: View {
    let levels: AudioLevels
    let muted: Bool
    var compact = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            bar(rms: levels.leftRMS, peak: levels.leftPeak)
            bar(rms: levels.rightRMS, peak: levels.rightPeak)
        }
        .frame(height: compact ? 16 : 22)
        .opacity(muted ? 0.35 : 1)
        .animation(.linear(duration: 0.06), value: levels)
    }

    private func bar(rms: Float, peak: Float) -> some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            ZStack(alignment: .bottom) {
                Capsule().fill(.white.opacity(0.16))
                Capsule()
                    .fill(LinearGradient(colors: [HUDGlass.readyGreen, HUDGlass.iceCyan, HUDGlass.warmGold, .red],
                                         startPoint: .bottom, endPoint: .top))
                    .frame(height: max(height * CGFloat(rms), 2))
                    .mask(alignment: .bottom) { Capsule() }
                Rectangle()
                    .fill(.white.opacity(0.85))
                    .frame(height: 1.5)
                    .offset(y: -height * CGFloat(peak) + 1)
                    .opacity(peak > 0.02 ? 1 : 0)
            }
        }
        .frame(width: compact ? 3.5 : 5)
    }
}

// MARK: - source + format popover

// clean native macos menu: one segmented hdr/sdr switch up top, hairline dividers, and single-line format
// rows w/ a checkmark gutter + quiet trailing spec (zero colored tag pills, zero nested boxes, zero jargon)
private func formatCompactFPS(_ fps: Double) -> String {
    let rounded = fps.rounded()
    if abs(fps - rounded) < 0.15 { return "\(Int(rounded))" }
    return HDMITimingInfo.formatRefresh(fps)
}

struct SourceAndFormatPopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let capture = model.capture
        @Bindable var store = model.settingsStore
        VStack(alignment: .leading, spacing: 0) {
            if capture.devices.count > 1 {
                Picker("Device", selection: Binding(get: { capture.activeDevice?.id ?? capture.preferredDeviceID },
                                                    set: { capture.preferredDeviceID = $0 })) {
                    ForEach(capture.devices) { device in
                        Text(device.name).tag(Optional(device.id))
                    }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }

            CardOutputSwitch()
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 8)

            PopoverDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    FormatMenuRow(title: "Auto",
                                  trailing: autoTrailing,
                                  trailingColor: HUDInk.secondary,
                                  selected: capture.formatSelectionID == nil,
                                  helpText: autoTooltip) {
                        capture.formatSelectionID = nil
                    }

                    ForEach(groupedOptions, id: \.0) { family, options in
                        PopoverDivider()
                            .padding(.vertical, 4)

                        Text(sectionHeader(for: family))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(HUDInk.secondary)
                            .padding(.horizontal, 10)
                            .padding(.top, 2)
                            .padding(.bottom, 3)

                        ForEach(options) { option in
                            let detail = trailingDetail(for: option)
                            FormatMenuRow(title: option.title,
                                          trailing: detail.text,
                                          trailingColor: detail.color,
                                          selected: capture.formatSelectionID == option.id,
                                          helpText: tooltip(for: option)) {
                                capture.formatSelectionID = option.id
                            }
                        }
                    }

                    if capture.formats.isEmpty {
                        Text("No capture device")
                            .font(.system(size: 12))
                            .foregroundStyle(HUDInk.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            .frame(maxHeight: 320)

            PopoverDivider()

            InspectorToggleRow(title: "Allow MJPEG in Auto", isOn: $store.settings.allowCompressedAuto, secondary: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
        }
        .frame(width: 264)
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private struct PickerOption: Identifiable {
        let format: CaptureFormatCandidate
        let frameRateCap: Double?
        let plannedFPS: Double

        var id: String {
            CaptureFormatSelection(formatID: format.id, frameRateCap: frameRateCap).rawID
        }

        var title: String {
            let res = HDMITimingInfo.resolutionLabel(width: format.width, height: format.height)
            let fps = formatCompactFPS(frameRateCap ?? plannedFPS)
            return "\(res) · \(fps) fps"
        }
    }

    private func sectionHeader(for family: CaptureFormatCandidate.Family) -> String {
        switch family {
        case .tenBit: "10-Bit"
        case .uncompressed420: "Uncompressed"
        case .uncompressed422: "Uncompressed 4:2:2"
        case .uncompressedRGB: "Uncompressed RGB"
        case .compressed: "Compressed"
        }
    }

    private var autoTrailing: String {
        let capture = model.capture
        if capture.formatSelectionID == nil, let active = capture.active {
            let res = HDMITimingInfo.resolutionLabel(width: active.format.width, height: active.format.height)
            let fps = formatCompactFPS(active.frameRate)
            return "\(res) \(fps)"
        }
        if let target = capture.target {
            let res = HDMITimingInfo.resolutionLabel(width: target.width, height: target.height)
            let fps = formatCompactFPS(target.frameRate)
            return "\(res) \(fps)"
        }
        return ""
    }

    private var autoTooltip: String {
        let capture = model.capture
        if capture.formatSelectionID == nil, let active = capture.active {
            let format = active.format
            let res = HDMITimingInfo.resolutionLabel(width: format.width, height: format.height)
            let fps = HDMITimingInfo.formatRefresh(active.frameRate)
            var out = "\(res) \(fps) fps \(format.encodingLabel)"
            if let bytes = CaptureBandwidth.bytesPerSecond(format, fps: active.frameRate) {
                out += String(format: " · %.0f MB/s", bytes / 1_000_000)
            }
            return "Auto Match: \(out)"
        }
        return "Automatically matches the best format your Mac's USB link can carry cleanly"
    }

    private func trailingDetail(for option: PickerOption) -> (text: String, color: Color) {
        let format = option.format
        if CaptureBandwidth.isBandwidthLimited(format, at: option.plannedFPS),
           let ceiling = CaptureBandwidth.maxFrameRate(format, budget: CaptureBandwidth.measuredCeilingBytesPerSecond) {
            return ("~\(Int(ceiling.rounded())) fps cap", HUDGlass.warmGold)
        }
        if format.isCompressedSource { return ("MJPEG", HUDInk.secondary) }
        if format.isTenBit { return (format.traits.shortName, HUDGlass.iceCyan) }
        return (format.traits.shortName, HUDInk.secondary)
    }

    private func tooltip(for option: PickerOption) -> String {
        let format = option.format
        var parts = ["\(format.width)×\(format.height)", format.traits.shortName]
        let fpsText = HDMITimingInfo.formatRefresh(option.plannedFPS)
        parts.append(option.frameRateCap != nil ? "locked \(fpsText) fps" : "\(fpsText) fps")
        if let bytes = CaptureBandwidth.bytesPerSecond(format, fps: option.plannedFPS) {
            parts.append(String(format: "%.0f MB/s", bytes / 1_000_000))
        }
        if format.isCompressedSource { parts.append("compressed") }
        return parts.joined(separator: " · ")
    }

    // big formats only (sub-720p modes are just noise for a 4k card), grouped by family. whenever an
    // uncompressed format hits the macos usb ceiling at the current hdmi rate (like 4k60 nv12), also offer
    // its fastest drop-free rate right beside it (4k30 nv12 at 373 MB/s)
    private var groupedOptions: [(CaptureFormatCandidate.Family, [PickerOption])] {
        let all = model.capture.formats
        let large = all.filter { $0.height >= 720 }
        let usable = large.isEmpty ? all : large
        let target = model.capture.target
        let activeSelection = model.capture.formatSelectionID.map(CaptureFormatSelection.parse)
        let grouped = Dictionary(grouping: usable, by: \.family)
        return grouped.keys.sorted().map { family in
            let sorted = (grouped[family] ?? []).sorted { lhs, rhs in
                lhs.pixelCount != rhs.pixelCount ? lhs.pixelCount > rhs.pixelCount : lhs.maxFrameRate > rhs.maxFrameRate
            }
            var options: [PickerOption] = []
            for format in sorted {
                let normalFPS = CaptureFormatRanker.frameRate(for: format, target: target)
                var caps: [Double] = []
                if let safeFPS = CaptureBandwidth.highestSafeFrameRate(for: format, at: normalFPS) {
                    caps.append(safeFPS.rounded())
                }
                if let activeSelection, activeSelection.formatID == format.id, let selectedCap = activeSelection.frameRateCap,
                   !caps.contains(where: { abs($0 - selectedCap) < 0.5 }) {
                    caps.append(selectedCap)
                }
                for cap in caps.sorted(by: >) {
                    let locked = CaptureFormatRanker.frameRate(for: format, target: target, cap: cap)
                    options.append(PickerOption(format: format, frameRateCap: cap, plannedFPS: locked))
                }
                options.append(PickerOption(format: format, frameRateCap: nil, plannedFPS: normalFPS))
            }
            return (family, options)
        }
    }
}

private struct PopoverDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.09))
            .frame(height: 1)
            .padding(.horizontal, 10)
    }
}

// prominent liquid glass segmented switch for raw hdr10 vs card sdr (dims itself while disabled)
private struct CardOutputSwitch: View {
    @Environment(AppModel.self) private var model

    private enum Mode: String, CaseIterable, Identifiable {
        case rawHDR10 = "Raw HDR10"
        case cardSDR = "Card SDR"
        var id: String { rawValue }
    }

    var body: some View {
        let hardware = model.hardware
        let usable = hardware.isDevicePresent && hardware.matchesSelectedCapture
        let raw = !hardware.effectiveCardToneMapping
        let applying = hardware.isApplyingToneMapping

        HStack(spacing: 8) {
            InspectorSegmented(options: Mode.allCases,
                               selection: Binding(get: { raw ? .rawHDR10 : .cardSDR }, set: { picked in
                                   let wantRaw = picked == .rawHDR10
                                   if wantRaw != raw { model.setCardToneMapping(!wantRaw) }
                               }),
                               label: \.rawValue,
                               size: .regular,
                               emphasis: .prominent)
                .disabled(!usable || applying)
                .accessibilityLabel("Card output")

            if applying {
                ProgressView()
                    .controlSize(.mini)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: applying)
        .help(helpText(raw: raw, usable: usable))
    }

    private func helpText(raw: Bool, usable: Bool) -> String {
        let hardware = model.hardware
        if !hardware.isDevicePresent { return "No Elgato 4K X connected" }
        if !usable { return "The connected 4K X isn't the active capture device" }
        return raw ? "Raw ST.2084 PQ passthrough into display EDR"
                   : "Card hardware tone mapping (HDR to SDR)"
    }
}

// crisp single-line native macos menu row: checkmark gutter on the left, clean format name, quiet right spec
private struct FormatMenuRow: View {
    let title: String
    let trailing: String
    let trailingColor: Color
    let selected: Bool
    let helpText: String
    let action: () -> Void

    private static let shape = ConcentricRectangle(corners: .concentric(minimum: 8), isUniform: true)

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(HUDGlass.iceCyan)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 14)

                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if !trailing.isEmpty {
                    Text(trailing)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(trailingColor)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 29)
            .contentShape(Self.shape)
            .background(Self.shape.fill(hovering ? Color.white.opacity(0.08) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.12), value: hovering)
        .help(helpText)
        .accessibilityLabel(trailing.isEmpty ? title : "\(title), \(trailing)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
