import PrismHDRCore
import SwiftUI

// translucent liquid glass inspector that slides in from the right. two focused tabs (Picture | Signal)
// keep the visible controls calm + uncluttered. macos 27 liquid glass controls throughout: stretching glass
// thumb segmented controls in recessed troughs, full weight regular sliders, glass header buttons, system
// dividers + full row disclosures, and every switch shares one uniform right-aligned size

struct CalibrationPanel: View {
    @Environment(AppModel.self) private var model
    @State private var tab: InspectorTab = .picture

    private enum InspectorTab: String, CaseIterable, Identifiable {
        case picture = "Picture"
        case signal = "Signal"
        var id: String { rawValue }
    }

    // scroll target for the diagnostics section, so expanding it glides it into view
    static let diagnosticsAnchor = "diagnostics"

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HUDGlass.panelRadius, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label {
                    Text("Calibration")
                        .font(.system(size: 14.5, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(HUDInk.primary)
                } icon: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HUDGlass.iceCyan)
                }
                Spacer()
                // real liquid glass header buttons, sharing one container so they blend like system chrome
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        Button {
                            model.settingsStore.resetToDefaults()
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .help("Reset all calibration settings")

                        Button {
                            model.toggleCalibration()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .help("Close (I)")
                        .accessibilityLabel("Close")
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            InspectorSegmented(options: InspectorTab.allCases, selection: $tab, label: \.rawValue, size: .regular,
                               emphasis: .prominent)
                .accessibilityLabel("Inspector section")
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            Divider()
                .padding(.horizontal, 16)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch tab {
                        case .picture:
                            PictureTabContent()
                        case .signal:
                            SignalTabContent {
                                withAnimation(.spring(duration: 0.45, bounce: 0)) {
                                    proxy.scrollTo(Self.diagnosticsAnchor, anchor: .top)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            }
        }
        .frame(width: 312)
        .containerShape(shape)
        .clipShape(shape)
        .glassEffect(HUDGlass.panel, in: shape)
        .environment(\.colorScheme, .dark)
        .onHover { model.hud.setHovering(.calibration, $0) }
    }
}

// MARK: - liquid glass inspector controls

// macos 27 liquid glass segmented control: a recessed obsidian trough w/ equal width segments, and a real
// .clear liquid glass thumb that stretches like a droplet between segments (its leading edge snaps ahead
// on a quick spring, the trailing edge catches up on a softer one). follows the environment: disabled dims
// it + drops the thumb to plain untinted glass, reduce motion moves the thumb instantly. voiceover sees a
// plain segmented Picker
struct InspectorSegmented<Option: Hashable & Identifiable>: View {
    enum Emphasis {
        // setting rows: a quiet white tinted thumb
        case standard
        // top level switches (Picture | Signal, Raw HDR10 | Card SDR): ice cyan tinted thumb
        case prominent
    }

    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var size: ControlSize
    var emphasis: Emphasis

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // the thumb's edges, in segment units (left = index, right = index + 1 at rest)
    @State private var leftEdge: CGFloat
    @State private var rightEdge: CGFloat
    @State private var hovered: Option?

    // thumb inset inside the trough, so the thumb sits concentric to it
    private static var inset: CGFloat { 2.5 }

    init(options: [Option], selection: Binding<Option>, label: @escaping (Option) -> String,
         size: ControlSize = .small, emphasis: Emphasis = .standard) {
        self.options = options
        self._selection = selection
        self.label = label
        self.size = size
        self.emphasis = emphasis
        let index = CGFloat(options.firstIndex(of: selection.wrappedValue) ?? 0)
        self._leftEdge = State(initialValue: index)
        self._rightEdge = State(initialValue: index + 1)
    }

    private var isSmall: Bool { size == .small || size == .mini }
    private var height: CGFloat { isSmall ? 28 : 32 }
    private var fontSize: CGFloat { isSmall ? 11.5 : 12 }
    private var selectedIndex: Int? { options.firstIndex(of: selection) }

    var body: some View {
        ZStack(alignment: .leading) {
            thumb
            HStack(spacing: 0) {
                ForEach(options) { option in
                    segment(option)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background {
            Capsule()
                .fill(.black.opacity(0.30))
                .overlay(Capsule().strokeBorder(.white.opacity(0.09), lineWidth: 0.5))
        }
        .opacity(isEnabled ? 1 : 0.42)
        .allowsHitTesting(isEnabled)
        .animation(.smooth(duration: 0.2), value: isEnabled)
        // user taps + external changes (reset, the card reporting back) all glide the thumb the same way
        .onChange(of: selectedIndex) { old, new in
            guard let new else { return }
            moveThumb(from: old, to: new)
        }
        .accessibilityRepresentation {
            Picker("", selection: $selection) {
                ForEach(options) { option in
                    Text(label(option)).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private var thumb: some View {
        GeometryReader { proxy in
            let inset = Self.inset
            let segment = proxy.size.width / CGFloat(max(options.count, 1))
            let width = max((rightEdge - leftEdge) * segment - inset * 2, 0)
            Color.clear
                .frame(width: width, height: max(proxy.size.height - inset * 2, 0))
                .glassEffect(thumbGlass, in: .capsule)
                .offset(x: leftEdge * segment + inset, y: inset)
        }
        .opacity(selectedIndex == nil ? 0 : 1)
        .allowsHitTesting(false)
    }

    private var thumbGlass: Glass {
        guard isEnabled else { return .clear }
        let tint = emphasis == .prominent ? HUDGlass.iceCyan.opacity(0.26) : Color.white.opacity(0.20)
        return Glass.clear.tint(tint).interactive()
    }

    private func segment(_ option: Option) -> some View {
        let active = option == selection
        let lifted = hovered == option && !active
        return Button {
            selection = option
        } label: {
            Text(label(option))
                .font(.system(size: fontSize, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? HUDInk.primary : (lifted ? HUDInk.metric : HUDInk.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    Capsule()
                        .fill(.white.opacity(lifted ? 0.06 : 0))
                        .padding(Self.inset)
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hovered = option
            } else if hovered == option {
                hovered = nil
            }
        }
        .animation(.smooth(duration: 0.14), value: lifted)
        .animation(.smooth(duration: 0.18), value: active)
    }

    // droplet stretch: the edge in the direction of travel leads on a snappy spring, the other edge trails
    // on a softer, slightly bouncier one, so the glass elongates mid flight + settles back into a capsule
    private func moveThumb(from old: Int?, to new: Int) {
        let left = CGFloat(new)
        let right = CGFloat(new + 1)
        guard !reduceMotion, let old, old != new else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                leftEdge = left
                rightEdge = right
            }
            return
        }
        let lead = Animation.spring(response: 0.26, dampingFraction: 0.84)
        let trail = Animation.spring(response: 0.42, dampingFraction: 0.74)
        if new > old {
            withAnimation(lead) { rightEdge = right }
            withAnimation(trail) { leftEdge = left }
        } else {
            withAnimation(lead) { leftEdge = left }
            withAnimation(trail) { rightEdge = right }
        }
    }
}

// one continuous inspector slider: never passes step: to Slider (that's what drew paper white's 321 tick
// bar + vertical thumb), snaps in the binding instead, and holds the hud up for the whole drag. regular
// size w/ a faint recessed track behind it, so a slider sitting at 0 (sdr boost, sharpness) has the same
// presence over a bright hdr picture as paper white
struct InspectorSlider: View {
    @Environment(AppModel.self) private var model
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var quantum: Double? = nil
    let valueText: String

    var body: some View {
        let range = range
        let quantum = quantum
        let binding = $value
        Slider(value: Binding(get: { binding.wrappedValue }, set: { raw in
            let snapped = quantum.map { (raw / $0).rounded() * $0 } ?? raw
            binding.wrappedValue = min(max(snapped, range.lowerBound), range.upperBound)
        }), in: range) { editing in
            model.hud.setDragging(editing)
        }
        .controlSize(.regular)
        .tint(HUDGlass.iceCyan)
        .frame(maxWidth: .infinity)
        .background(alignment: .center) {
            Capsule()
                .fill(.white.opacity(0.10))
                .frame(height: 4)
                .padding(.horizontal, 2)
        }
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
    }
}

// full row disclosure header: the whole row is the hit target (not just the tiny chevron), a quiet hover
// pill that bleeds 8 pt past the content edge, a chevron that rotates 0 -> 90 deg, + an optional trailing
// detail. content slides in from just above + fades, clipped so it never draws over its neighbours
struct InspectorDisclosure<Trailing: View, Content: View>: View {
    enum Level {
        case section, nested

        var minHeight: CGFloat { self == .section ? 32 : 26 }
        var chevronSize: CGFloat { self == .section ? 10 : 8.5 }
        var titleSize: CGFloat { self == .section ? 11.5 : 11 }
    }

    let title: String
    @Binding var isExpanded: Bool
    var level: Level = .section
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let lifted = hovering || isExpanded
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.30, bounce: 0)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: level.chevronSize, weight: .semibold))
                        .foregroundStyle(lifted ? HUDInk.primary : HUDInk.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14)
                    Text(title)
                        .font(.system(size: level.titleSize, weight: .medium))
                        .foregroundStyle(lifted ? HUDInk.primary : (level == .section ? HUDInk.secondary : HUDInk.metric))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    trailing
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: level.minHeight, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(InspectorRowPressStyle(hovering: hovering))
            .onHover { hovering = $0 }
            .animation(.smooth(duration: 0.14), value: hovering)
            .padding(.horizontal, -8)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Toggles section")

            if isExpanded {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // clipped top + bottom so the slide never draws over the header, but not at the sides,
                    // where nested rows' hover pills bleed 8 pt past the column
                    .clipShape(VerticalClip(sideBleed: 12))
                    .transition(reduceMotion
                        ? .opacity
                        : .asymmetric(insertion: .opacity.combined(with: .offset(y: -6)), removal: .opacity))
            }
        }
    }
}

extension InspectorDisclosure where Trailing == EmptyView {
    init(title: String, isExpanded: Binding<Bool>, level: Level = .section, @ViewBuilder content: () -> Content) {
        self.init(title: title, isExpanded: isExpanded, level: level, trailing: { EmptyView() }, content: content)
    }
}

private struct VerticalClip: Shape {
    let sideBleed: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -sideBleed, dy: 0))
    }
}

// subtle flat press feedback for full row headers: a soft white wash, no scale bounce
private struct InspectorRowPressStyle: ButtonStyle {
    let hovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.11 : (hovering ? 0.07 : 0)))
            )
            .animation(.smooth(duration: 0.14), value: configuration.isPressed)
    }
}

// one uniform right-aligned switch row shared across the whole app so every toggle matches in size + edge
struct InspectorToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var disabled = false
    var secondary = false

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: secondary ? .regular : .medium))
                .foregroundStyle(secondary ? HUDInk.metric : HUDInk.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(HUDGlass.iceCyan)
                .disabled(disabled)
        }
        .opacity(disabled ? 0.45 : 1)
    }
}

// MARK: - layout helpers

struct SettingRow<Content: View>: View {
    let title: String
    var detail: String?
    // slider rows breathe a little more (8) so the regular thumb never crowds the title line
    var spacing: CGFloat = 6
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HUDInk.secondary)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
            }
            content
        }
    }
}

struct DiagnosticRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(HUDInk.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HUDInk.metric)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct RawHexDisclosure: View {
    let title: String
    let bytes: [UInt8]
    @State private var expanded = false

    var body: some View {
        InspectorDisclosure(title: title, isExpanded: $expanded, level: .nested) {
            Text("\(bytes.count) B")
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HUDInk.secondary)
        } content: {
            Text(HDMIInfoFrameParser.hexDump(bytes))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(HUDInk.metric)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(ConcentricRectangle(corners: .concentric(minimum: 10), isUniform: true).fill(.black.opacity(0.28)))
                .padding(.top, 4)
                .padding(.bottom, 2)
        }
    }
}

// MARK: - picture tab (the 6 everyday controls, fits without scrolling)

private struct PictureTabContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var store = model.settingsStore
        let settings = model.settings

        EDRHeadroomMeter(screenName: model.display.screenName,
                         current: model.display.currentHeadroom,
                         potential: model.display.potentialHeadroom,
                         effective: model.effectiveHeadroom,
                         paperWhite: settings.paperWhiteNits)

        InspectorToggleRow(title: "Auto Headroom",
                           isOn: Binding(get: { settings.autoHeadroom }, set: { model.setAutoHeadroom($0) }),
                           secondary: true)

        if !settings.autoHeadroom {
            let headroomText = String(format: "%.1f×", settings.peakHeadroomOverride)
            SettingRow(title: "Headroom", detail: headroomText, spacing: 8) {
                InspectorSlider(label: "Headroom", value: $store.settings.peakHeadroomOverride,
                                range: RenderSettings.headroomRange, valueText: headroomText)
            }
        }

        Divider()

        SettingRow(title: "Mode", detail: settings.hdrMode == .auto ? model.effectiveTransfer.label : nil) {
            InspectorSegmented(options: HDRMode.allCases, selection: $store.settings.hdrMode, label: \.label)
                .accessibilityLabel("Mode")
        }

        let paperWhiteText = String(format: "%.0f nits", settings.paperWhiteNits)
        SettingRow(title: "Paper White", detail: paperWhiteText, spacing: 8) {
            InspectorSlider(label: "Paper White", value: $store.settings.paperWhiteNits,
                            range: RenderSettings.paperWhiteRange, quantum: 1, valueText: paperWhiteText)
        }

        SettingRow(title: "Tone Curve",
                   detail: String(format: "%.0f → %.0f",
                                  model.makeRenderConfiguration().effectiveSourcePeakNits(for: model.effectiveTransfer),
                                  EDR.targetPeakNits(headroom: model.effectiveHeadroom, paperWhiteNits: settings.paperWhiteNits))) {
            InspectorSegmented(options: ToneMappingCurve.allCases, selection: $store.settings.toneMappingCurve, label: \.label)
                .disabled(settings.outputPipeline == .nativePQ)
                .accessibilityLabel("Tone Curve")
        }
        .help(settings.outputPipeline == .nativePQ ? "Native PQ hands tone mapping to the display" : "")

        SettingRow(title: "Debanding") {
            InspectorSegmented(options: DebandStrength.allCases, selection: $store.settings.debandStrength) { preset in
                preset == .medium ? "Med" : preset.label
            }
            .accessibilityLabel("Debanding")
        }

        let sharpnessText = settings.sharpness > 0 ? String(format: "%.0f%%", settings.sharpness * 100) : "Off"
        SettingRow(title: "Sharpness", detail: sharpnessText, spacing: 8) {
            InspectorSlider(label: "Sharpness", value: $store.settings.sharpness, range: 0...1, valueText: sharpnessText)
        }
    }
}

// MARK: - signal tab (pipeline, card switches + collapsible diagnostics)

private struct SignalTabContent: View {
    @Environment(AppModel.self) private var model
    // glides the diagnostics section into view once it's expanded
    let revealDiagnostics: @MainActor () -> Void

    var body: some View {
        @Bindable var store = model.settingsStore
        let settings = model.settings
        let hardware = model.hardware
        let cardUsable = hardware.isDevicePresent && hardware.matchesSelectedCapture

        SettingRow(title: "Output") {
            InspectorSegmented(options: OutputPipeline.allCases, selection: $store.settings.outputPipeline) { pipe in
                pipe == .extendedLinearEDR ? "EDR" : "Native PQ"
            }
            .accessibilityLabel("Output")
        }

        SettingRow(title: "Color Range", detail: model.resolvedSource.range.rawValue) {
            InspectorSegmented(options: ColorRangeSetting.allCases, selection: $store.settings.colorRange, label: \.label)
                .accessibilityLabel("Color Range")
        }

        SettingRow(title: "Matrix", detail: model.resolvedSource.matrix.label) {
            InspectorSegmented(options: YCbCrMatrixSetting.allCases, selection: $store.settings.ycbcrMatrix, label: \.label)
                .accessibilityLabel("Matrix")
        }

        SettingRow(title: "Scaling") {
            InspectorSegmented(options: ScalingFilter.allCases, selection: $store.settings.scalingFilter) { filter in
                filter == .catmullRom ? "Catmull" : filter.label
            }
            .accessibilityLabel("Scaling")
        }

        let boostText = settings.sdrHighlightBoost > 0 ? String(format: "%.0f%%", settings.sdrHighlightBoost * 100) : "Off"
        SettingRow(title: "SDR Boost", detail: boostText, spacing: 8) {
            InspectorSlider(label: "SDR Boost", value: $store.settings.sdrHighlightBoost, range: 0...1, valueText: boostText)
        }

        SettingRow(title: "Snapshot") {
            InspectorSegmented(options: SnapshotFormat.allCases, selection: $store.settings.snapshotFormat) { fmt in
                fmt == .pqPNG16 ? "PQ PNG" : "TIFF"
            }
            .accessibilityLabel("Snapshot")
        }

        Divider()

        VStack(alignment: .leading, spacing: 10) {
            InspectorToggleRow(title: "Card Tone Map",
                               isOn: Binding(get: { hardware.effectiveCardToneMapping },
                                             set: { model.setCardToneMapping($0) }),
                               disabled: !cardUsable || hardware.isApplyingToneMapping)
                .help(hardware.effectiveCardToneMapping ? "Card tone maps HDR to SDR" : "Raw ST.2084 PQ passthrough")

            if let status = toneStatus(hardware) {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(HUDInk.secondary)
            }

            InspectorToggleRow(title: "Disable on connect", isOn: $store.settings.autoDisableCardTonemap, secondary: true)
            InspectorToggleRow(title: "Restore on quit", isOn: $store.settings.restoreTonemapOnQuit, secondary: true)
        }

        Divider()

        SignalDiagnosticsSection(reveal: revealDiagnostics)
            .id(CalibrationPanel.diagnosticsAnchor)
    }

    private func toneStatus(_ hardware: ElgatoHardwareMonitor) -> String? {
        if hardware.isDevicePresent, !hardware.matchesSelectedCapture {
            return "4K X isn't the active capture device"
        }
        if hardware.elgatoStudioRunning {
            return "Paused while Elgato Studio is open"
        }
        guard let requested = hardware.requestedToneMapping else { return nil }
        func word(_ value: Bool?) -> String { value.map { $0 ? "ON" : "OFF" } ?? "unknown" }
        if hardware.isApplyingToneMapping {
            return "Switching tone mapping \(word(requested))…"
        }
        if hardware.cardToneMappingEnabled == requested { return nil }
        return "Requested \(word(requested)), card reads \(word(hardware.cardToneMappingEnabled))"
    }
}

// MARK: - edr headroom bar

struct EDRHeadroomMeter: View {
    let screenName: String
    let current: Double
    let potential: Double
    let effective: Double
    let paperWhite: Double

    var body: some View {
        let scaleMax = max(potential, effective, 2)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(screenName)
                    .foregroundStyle(HUDInk.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(String(format: "%.1f× / %.1f×", effective, potential))
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(HUDInk.secondary)
                    .lineLimit(1)
            }
            .font(.system(size: 11.5, weight: .medium))

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.10))
                    Capsule()
                        .fill(.white.opacity(0.18))
                        .frame(width: proxy.size.width * CGFloat(min(potential / scaleMax, 1)))
                    Capsule()
                        .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.56, blue: 1.0), HUDGlass.iceCyan, HUDGlass.iceCyanInk],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(proxy.size.width * CGFloat(min(effective / scaleMax, 1)), 6))
                    // 1.0x (sdr white) reference tick, centred on its mark + a touch taller than the bar
                    Capsule()
                        .fill(.white.opacity(0.9))
                        .frame(width: 2, height: 8)
                        .offset(x: proxy.size.width * CGFloat(1 / scaleMax) - 1)
                }
            }
            .frame(height: 6)
            .animation(.smooth, value: effective)
        }
        .help(String(format: "Live %.1f× of %.1f× max · Peak ≈ %.0f nits at %.0f nit paper white", current, potential, effective * paperWhite, paperWhite))
    }
}

// MARK: - collapsible diagnostics

private struct SignalDiagnosticsSection: View {
    @Environment(AppModel.self) private var model
    let reveal: @MainActor () -> Void
    @AppStorage("inspector.diagnosticsExpanded") private var expanded = false

    var body: some View {
        let hardware = model.hardware
        let signal = hardware.signal
        let resolved = model.resolvedSource
        InspectorDisclosure(title: "Signal Diagnostics", isExpanded: $expanded) {
            // a quiet heads up while collapsed: the card has reported errors worth a look
            if !expanded && !hardware.lastErrors.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(HUDGlass.warmGold)
                    .transition(.opacity)
                    .accessibilityLabel("Recent errors")
            }
        } content: {
            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    DiagnosticRow(label: "Card", value: hardware.deviceInfo.map { "\($0.productName) · \($0.speedLabel)" } ?? (hardware.isDevicePresent ? "connecting…" : "not connected"))
                    if let firmware = hardware.firmware {
                        DiagnosticRow(label: "Firmware", value: firmware)
                    }
                    DiagnosticRow(label: "HDMI", value: cableText(signal))
                    if let timing = signal.timing {
                        DiagnosticRow(label: "Timing", value: timing.description)
                    }
                    DiagnosticRow(label: "VRR", value: signal.vtem?.summary ?? "off")
                    if let spd = signal.spd {
                        DiagnosticRow(label: "Source", value: "\(spd.product.isEmpty ? "—" : spd.product) · \(spd.vendor)")
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    if let hdr = signal.hdr {
                        DiagnosticRow(label: "EOTF", value: "\(hdr.transfer.label) (\(hdr.rawEOTF))")
                        if hdr.maxMasteringLuminance > 0 {
                            DiagnosticRow(label: "Mastering", value: String(format: "%.0f / %.4f nits", hdr.maxMasteringLuminance, hdr.minMasteringLuminance))
                        }
                        if hdr.maxCLL > 0 || hdr.maxFALL > 0 {
                            DiagnosticRow(label: "MaxCLL/FALL", value: String(format: "%.0f / %.0f nits", hdr.maxCLL, hdr.maxFALL))
                        }
                    } else {
                        DiagnosticRow(label: "EOTF", value: "SDR")
                    }
                    if let avi = signal.avi {
                        DiagnosticRow(label: "AVI", value: "\(avi.colorFormat.label) · \(avi.colorimetry.label)")
                    }
                    DiagnosticRow(label: "Card HDR2SDR", value: toneText(hardware))
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    DiagnosticRow(label: "Capture", value: captureText(model.capture.active))
                    DiagnosticRow(label: "Decoding", value: resolved.width > 0
                        ? "\(FourCC.string(resolved.pixelFormat)) \(resolved.bitDepth)-bit · \(resolved.matrix.label) · \(resolved.range.rawValue)"
                        : "—")
                    DiagnosticRow(label: "Latency", value: String(format: "%.1f ms · %.2f ms GPU", model.performance.latencyMilliseconds, model.performance.gpuMilliseconds))
                    DiagnosticRow(label: "Frame rate", value: String(format: "%.1f in · %.1f out", model.performance.captureFPS, model.performance.renderFPS))
                    DiagnosticRow(label: "Drops / skips", value: "\(model.performance.captureDrops) · \(model.performance.rendererSkips)")
                }

                VStack(alignment: .leading, spacing: 2) {
                    if !hardware.raw.drm.isEmpty { RawHexDisclosure(title: "DRM InfoFrame", bytes: hardware.raw.drm) }
                    if !hardware.raw.avi.isEmpty { RawHexDisclosure(title: "AVI InfoFrame", bytes: hardware.raw.avi) }
                    if !hardware.raw.spd.isEmpty { RawHexDisclosure(title: "SPD InfoFrame", bytes: hardware.raw.spd) }
                    if !hardware.raw.vtem.isEmpty { RawHexDisclosure(title: "VTEM", bytes: hardware.raw.vtem) }
                    if !hardware.raw.timing.isEmpty { RawHexDisclosure(title: "Raw timing", bytes: hardware.raw.timing) }
                }

                if !hardware.lastErrors.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Recent errors")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(HUDGlass.warmGold)
                        ForEach(hardware.lastErrors.prefix(4), id: \.self) { error in
                            Text(error)
                                .font(.system(size: 10.5))
                                .foregroundStyle(HUDInk.secondary)
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
        .onChange(of: expanded) { _, isExpanded in
            guard isExpanded else { return }
            // after the expand spring has laid the content out, so the scroll lands on its final size
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                reveal()
            }
        }
    }

    private func captureText(_ active: ActiveCaptureInfo?) -> String {
        guard let active else { return "—" }
        let format = active.format
        let res = HDMITimingInfo.resolutionLabel(width: format.width, height: format.height)
        let fps = HDMITimingInfo.formatRefresh(active.frameRate)
        let mode = format.isCompressedSource ? "MJPEG" : format.traits.shortName
        var text = "\(res) @ \(fps) \(mode)"
        if let bytes = CaptureBandwidth.bytesPerSecond(format, fps: active.frameRate) {
            text += String(format: " · %.0f MB/s", bytes / 1_000_000)
        }
        return text
    }

    private func cableText(_ signal: HDMISignalState) -> String {
        switch (signal.cableConnected, signal.videoStable) {
        case (false?, _): "unplugged"
        case (_, true?): "connected · stable"
        case (_, false?): "connected · unstable"
        case (true?, nil): "connected"
        default: "unknown"
        }
    }

    private func toneText(_ hardware: ElgatoHardwareMonitor) -> String {
        let setting = hardware.cardToneMappingEnabled.map { $0 ? "ON" : "OFF (raw HDR)" } ?? "unknown"
        let engaged = hardware.hdr2sdrEngaged.map { $0 ? "engaged" : "idle" } ?? "?"
        return "\(setting) · \(engaged)"
    }
}
