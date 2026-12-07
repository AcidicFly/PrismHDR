import AppKit
import Observation
import PrismHDRCore
import SwiftUI

// the one object that wires capture, usb telemetry, audio, display tracking and the renderer together
// everything ui facing lives on the main actor; the heavy lifting happens in the actors it owns

// MARK: - small ui value types

enum HDRBadgeKind: Equatable {
    case hdr10
    case hlg
    case sdr

    var label: String {
        switch self {
        case .hdr10: "HDR10"
        case .hlg: "HLG"
        case .sdr: "SDR"
        }
    }

    var symbol: String {
        switch self {
        case .hdr10: "sun.max.fill"
        case .hlg: "sparkles"
        case .sdr: "circle.lefthalf.filled"
        }
    }

    // amber / gold prism for pq, cool blue for hlg, quiet neutral for sdr
    var tint: Color {
        switch self {
        case .hdr10: Color(red: 1.0, green: 0.72, blue: 0.18)
        case .hlg: Color(red: 0.32, green: 0.62, blue: 1.0)
        case .sdr: Color.white.opacity(0.35)
        }
    }

    var isHDR: Bool { self != .sdr }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let symbol: String
    let isError: Bool
}

// never one lumped "drops" number: what the card / driver lost and what our own renderer skipped are
// different problems w/ different fixes, so they're tracked + shown separately (per capture session)
struct PerformanceSample: Equatable {
    // unique frames arriving from the card
    var captureFPS: Double = 0
    // frames that really reached the glass
    var renderFPS: Double = 0
    var gpuMilliseconds: Double = 0
    // capture callback -> presentedTime, smoothed
    var latencyMilliseconds: Double = 0
    // avfoundation didDrop: lost before we ever saw it
    var captureDrops = 0
    // superseded in the mailbox + skipped / discarded presents
    var rendererSkips = 0
    // newer frame replaced an older one before vsync (normal when the source outruns the display)
    var superseded = 0
    var skippedPresents = 0
}

enum IdleReason: Equatable {
    case starting
    case permission
    case noDevice
    case noSignal
    case waitingForVideo
    case failed(String)
    case rendererFailed(String)

    var title: String {
        switch self {
        case .starting: "Starting capture"
        case .permission: "Camera access needed"
        case .noDevice: "Connect your capture card"
        case .noSignal: "Waiting for HDMI signal"
        case .waitingForVideo: "Waiting for video"
        case .failed: "Capture hiccup"
        case .rendererFailed: "Metal renderer unavailable"
        }
    }

    var detail: String {
        switch self {
        case .starting: "Spinning up the low-latency pipeline…"
        case .permission: "PrismHDR needs camera + microphone access to show your capture card. Enable it in System Settings → Privacy & Security."
        case .noDevice: "Plug in the Elgato 4K X (or any UVC capture card) and it'll show up here automatically."
        case .noSignal: "The card is connected but nothing is coming in over HDMI. Wake your console or check the cable."
        case .waitingForVideo: "The card is connected, waiting for the first frame…"
        case .failed(let message): message
        case .rendererFailed(let message): message
        }
    }

    var symbol: String {
        switch self {
        case .starting, .waitingForVideo: "hourglass"
        case .permission: "lock.shield"
        case .noDevice: "cable.connector"
        case .noSignal: "tv.slash"
        case .failed, .rendererFailed: "exclamationmark.triangle"
        }
    }
}

// MARK: - hud auto hide

// the bits of hud that keep it awake while the pointer is over them
enum HUDHoverRegion: Hashable {
    case topBar
    case topBarControls
    case calibration
    case splitDivider
}

@MainActor
@Observable
final class HUDController {
    private(set) var isVisible = true
    // every region the pointer is over right now. a set (not one bool) so leaving one pill while entering
    // its neighbour can't race the flag back to false
    private(set) var hoveredRegions: Set<HUDHoverRegion> = []
    // a slider / divider drag in progress, the hud never fades out from under a drag
    private(set) var isDraggingControl = false
    var calibrationOpen = false {
        didSet { if calibrationOpen != oldValue { registerActivity() } }
    }
    var popoverOpen = false {
        didSet { if popoverOpen != oldValue { registerActivity() } }
    }
    // false for a beat right after the live hud reappears, so the click (or a quick second one) that woke
    // it can never land on a button that just materialized under the pointer
    private(set) var acceptsInput = true
    // bumped to ask every open top bar popover to close (the bar owns the popover bindings)
    private(set) var popoverDismissal = 0

    @ObservationIgnored var autoHideAllowed: () -> Bool = { true }
    @ObservationIgnored var onVisibilityChange: ((Bool) -> Void)?
    @ObservationIgnored private var lastActivity = ContinuousClock.now
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var revealGuardTask: Task<Void, Never>?

    static let idleDelay: Duration = .milliseconds(2800)
    static let revealInputGuard: Duration = .milliseconds(220)

    var isHoveringControls: Bool { !hoveredRegions.isEmpty }

    func start() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                self?.tick()
            }
        }
    }

    // called on real pointer moves, so it only touches unobserved state unless the hud is hidden
    // animated: false wakes the hud in place (no fade), for the stage coordinator, which needs the live
    // capsules already on screen to morph them back into the standby ones
    func registerActivity(animated: Bool = true) {
        lastActivity = .now
        if !isVisible {
            if animated {
                setVisible(true)
            } else {
                setVisibleUnanimated(true)
            }
        }
    }

    func setHovering(_ region: HUDHoverRegion, _ hovering: Bool) {
        if hovering {
            // a hidden hud can't be hovered (hit testing is off), late enter events from the fade don't count
            guard isVisible, !hoveredRegions.contains(region) else { return }
            hoveredRegions.insert(region)
            registerActivity()
        } else if hoveredRegions.contains(region) {
            hoveredRegions.remove(region)
            lastActivity = .now
        }
    }

    func dismissPopovers() {
        popoverDismissal &+= 1
        if popoverOpen { popoverOpen = false }
    }

    func setDragging(_ dragging: Bool) {
        guard dragging != isDraggingControl else { return }
        isDraggingControl = dragging
        registerActivity()
    }

    // h: hiding also closes calibration, otherwise the drawer would float there w/o its hud
    func toggle() {
        lastActivity = .now
        let show = !isVisible
        withAnimation(.smooth(duration: show ? 0.25 : 0.4)) {
            if !show { calibrationOpen = false }
            setVisibleUnanimated(show)
        }
    }

    private var canAutoHide: Bool {
        hoveredRegions.isEmpty && !isDraggingControl && !calibrationOpen && !popoverOpen && autoHideAllowed()
    }

    private func tick() {
        guard isVisible, canAutoHide, ContinuousClock.now - lastActivity > Self.idleDelay else { return }
        setVisible(false)
    }

    private func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        withAnimation(.smooth(duration: visible ? 0.25 : 0.5)) {
            setVisibleUnanimated(visible)
        }
    }

    private func setVisibleUnanimated(_ visible: Bool) {
        guard visible != isVisible else { return }
        // the dock (+ its popovers) leaves the hierarchy once hidden. cleared *before* the flip, so the
        // didSet's activity bump can't bring the hud straight back
        if !visible && popoverOpen { popoverOpen = false }
        // waking the live hud: hold input for 220 ms so the waking click can't press what appears under it
        revealGuardTask?.cancel()
        revealGuardTask = nil
        if visible && autoHideAllowed() {
            acceptsInput = false
            revealGuardTask = Task { [weak self] in
                try? await Task.sleep(for: Self.revealInputGuard)
                guard let self, !Task.isCancelled else { return }
                self.revealGuardTask = nil
                self.acceptsInput = true
            }
        } else if !acceptsInput {
            acceptsInput = true
        }
        isVisible = visible
        if !visible {
            // nothing is hoverable once it's gone, stale regions would block the next auto hide
            if !hoveredRegions.isEmpty { hoveredRegions.removeAll() }
            if isDraggingControl { isDraggingControl = false }
        }
        onVisibilityChange?(visible)
    }
}

// MARK: - app model

@MainActor
@Observable
final class AppModel {
    let settingsStore: SettingsStore
    let display = DisplayMonitor()
    let hud = HUDController()
    let hardware = ElgatoHardwareMonitor()
    let capture: CaptureEngine
    let audio: AudioPassthroughEngine
    let renderer: HDRRenderer?
    let rendererError: String?

    private(set) var performance = PerformanceSample()
    private(set) var resolvedSource = ResolvedSourceInfo()
    private(set) var toast: ToastMessage?
    // bumps only once a snapshot really grabbed a frame, drives the shutter flash
    private(set) var flashCount = 0
    private(set) var isFrozen = false
    private(set) var isFullScreen = false
    private(set) var isTransitioningFullScreen = false
    private(set) var framesFlowing = false
    private(set) var isWindowVisible = false
    // the standby <-> live liquid portal is sweeping (StageCoordinator): the display link runs at the
    // panel's full rate for it, so even a 24 / 30 fps source gets a 60-120 hz liquid transition
    private(set) var isPortalSweeping = false
    // `--demo`: simulated live 60 fps HDR10 capture feed (no capture card required)
    let isDemoMode = CommandLine.arguments.contains("--demo")
    private(set) var demoConnected = true
    // vertical centre of the traffic lights below the window's top edge + where they end horizontally,
    // the windowed top bar lines up on them (defaults match macOS unified toolbar before attach runs)
    private(set) var trafficLightCenterY: CGFloat = 26
    private(set) var trafficLightTrailingX: CGFloat = 79

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var telemetry = FrameTelemetryTracker()
    @ObservationIgnored private var lastStatsTime = ContinuousClock.now
    @ObservationIgnored private var lastPacing: DisplayPacing.FrameRateRange?
    @ObservationIgnored private var lastPushedConfiguration: RenderConfiguration?
    @ObservationIgnored private var windowObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var appObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastFrameTime: ContinuousClock.Instant?
    @ObservationIgnored private let windowDelegateProxy = WindowDelegateProxy()
    @ObservationIgnored private var terminationStarted = false
    @ObservationIgnored private var terminationCompletion: (@MainActor () -> Void)?
    @ObservationIgnored private var windowClosing = false
    @ObservationIgnored private var sleepActivity: (any NSObjectProtocol)?
    // set synchronously the moment we ask for a fullscreen toggle, before appkit's will-enter / will-exit
    // arrives, so a second request (double click + f, a stray double double click) can't re-enter
    @ObservationIgnored private var fullScreenRequestPending = false
    @ObservationIgnored private var fullScreenRequestReset: Task<Void, Never>?
    @ObservationIgnored private var demoGenerator: DemoSignalGenerator?

    var settings: RenderSettings {
        get { settingsStore.settings }
        set { settingsStore.settings = newValue }
    }

    init() {
        let store = SettingsStore()
        settingsStore = store
        let renderer: HDRRenderer?
        let rendererError: String?
        do {
            renderer = try HDRRenderer()
            rendererError = nil
        } catch {
            renderer = nil
            rendererError = String(describing: error)
        }
        self.renderer = renderer
        self.rendererError = rendererError
        capture = CaptureEngine(renderer: renderer,
                                formatSelectionID: store.settings.captureFormatID,
                                preferredDeviceID: store.settings.preferredDeviceID,
                                allowCompressedAuto: store.settings.allowCompressedAuto)
        audio = AudioPassthroughEngine(volume: store.settings.audioVolume, isMuted: store.settings.audioMuted)
    }

    // MARK: startup

    func start() {
        guard !started else { return }
        started = true

        hud.autoHideAllowed = { [weak self] in
            guard let self else { return false }
            if self.isDemoMode {
                return self.demoConnected && self.framesFlowing && self.idleReason == nil
            }
            return self.capture.status.isRunning && self.framesFlowing && self.idleReason == nil
        }
        hud.onVisibilityChange = { [weak self] visible in
            self?.hudVisibilityChanged(visible)
        }
        hud.start()

        if isDemoMode {
            if let renderer {
                let generator = DemoSignalGenerator(renderer: renderer)
                demoGenerator = generator
                framesFlowing = true
                lastFrameTime = ContinuousClock.now
                generator.start()
            }
        } else {
            hardware.shouldAutoDisableToneMapping = { [weak self] in
                self?.settings.autoDisableCardTonemap ?? false
            }
            hardware.start()

            capture.onPreferencesChanged = { [weak self] formatID, deviceID in
                guard let self else { return }
                self.settings.captureFormatID = formatID
                self.settings.preferredDeviceID = deviceID
            }
            capture.onActiveDeviceChanged = { [weak self] device in
                guard let self else { return }
                // usb telemetry, hdr metadata, card writes + audio all follow the device the session really uses
                self.hardware.selectCaptureDevice(device)
                self.syncAudioTarget()
                self.applyWindowPreferences()
            }
            capture.onNotice = { [weak self] notice in
                self?.showToast(notice.text, symbol: notice.symbol, isError: notice.isError)
            }
            capture.start()
            audio.start()
            syncAudioTarget()
        }

        let center = NotificationCenter.default
        appObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            // never leave the pointer hidden over some other app
            MainActor.assumeIsolated { NSCursor.setHiddenUntilMouseMoves(false) }
        })
        appObservers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateCursorHiding()
                self?.updateWindowVisibility()
            }
        })
        appObservers.append(center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateWindowVisibility() }
        })
        appObservers.append(center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateWindowVisibility() }
        })

        trackRenderConfiguration()
        trackCaptureTarget()
        trackCapturePreferences()
        trackAudioPreferences()
        trackAudioDevice()
        trackWindowPreferences()
        trackDisplayPacing()
        trackSleepPrevention()
        startStatsLoop()
    }

    // MARK: observation loops (withObservationTracking re-arms itself after every change)

    private func trackRenderConfiguration() {
        let configuration = withObservationTracking {
            makeRenderConfiguration()
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackRenderConfiguration() }
        }
        guard configuration != lastPushedConfiguration else { return }
        lastPushedConfiguration = configuration
        renderer?.enqueue { $0.update(configuration: configuration) }
    }

    // hdmi timing only steers the capture format when it's the same physical card
    private func trackCaptureTarget() {
        let timing = withObservationTracking {
            hardware.matchesSelectedCapture ? hardware.signal.timing : nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackCaptureTarget() }
        }
        guard !terminationStarted else { return }
        capture.updateTarget(from: timing)
    }

    private func trackCapturePreferences() {
        let allow = withObservationTracking {
            settings.allowCompressedAuto
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackCapturePreferences() }
        }
        if capture.allowCompressedAuto != allow { capture.allowCompressedAuto = allow }
    }

    private func trackAudioPreferences() {
        let values = withObservationTracking {
            (audio.volume, audio.isMuted)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackAudioPreferences() }
        }
        if settings.audioVolume != values.0 { settings.audioVolume = values.0 }
        if settings.audioMuted != values.1 { settings.audioMuted = values.1 }
        syncMetering()
    }

    func setPortalSweeping(_ sweeping: Bool) {
        guard isPortalSweeping != sweeping else { return }
        isPortalSweeping = sweeping
    }

    // the display link ticks at the capture rate (or a clean multiple) inside the screen's vrr window, flat
    // out at the panel's max while the liquid portal sweeps
    private func trackDisplayPacing() {
        let inputs = withObservationTracking {
            (isPortalSweeping ? nil : capture.active?.frameRate, display.minimumFramesPerSecond,
             display.maximumRefreshFramesPerSecond)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackDisplayPacing() }
        }
        let range = DisplayPacing.frameRateRange(captureFPS: inputs.0, displayMinFPS: inputs.1, displayMaxFPS: inputs.2)
        guard range != lastPacing else { return }
        lastPacing = range
        renderer?.enqueue { $0.setPacing(range) }
    }

    // keeps display sleep, screensaver, idle system sleep + app nap away while live video is on screen
    private func trackSleepPrevention() {
        let prevent = withObservationTracking {
            let hasLiveSignal = !(isElgatoActive && (hardware.signal.cableConnected == false || hardware.signal.videoStable == false))
            return SleepPreventionPolicy.shouldPreventSleep(isRunning: capture.status.isRunning && rendererError == nil,
                                                            framesFlowing: framesFlowing,
                                                            hasLiveSignal: hasLiveSignal,
                                                            isFrozen: isFrozen,
                                                            isWindowVisible: isWindowVisible,
                                                            isTerminating: terminationStarted)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackSleepPrevention() }
        }
        applySleepPrevention(prevent)
    }

    private func applySleepPrevention(_ prevent: Bool) {
        let active = prevent && !terminationStarted
        if active, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: "PrismHDR live video playback"
            )
        } else if !active, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    // the usb serial shows up once the card's been polled, it disambiguates two identical cards' audio
    private func trackAudioDevice() {
        _ = withObservationTracking {
            (hardware.deviceInfo?.serial, hardware.matchesSelectedCapture)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackAudioDevice() }
        }
        syncAudioTarget()
    }

    private func syncAudioTarget() {
        guard !terminationStarted else { return }
        let device = capture.activeDevice
        var serial: String?
        if let device, device.isElgato4KX, hardware.matchesSelectedCapture, let info = hardware.deviceInfo, !info.serial.isEmpty {
            serial = info.serial
        }
        audio.select(video: device?.descriptor, usbSerial: serial)
    }

    private func trackWindowPreferences() {
        _ = withObservationTracking {
            (settings.aspectLock, settings.alwaysOnTop, videoAspect)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackWindowPreferences() }
        }
        applyWindowPreferences()
    }

    // MARK: render configuration

    // forced modes win, otherwise the elgato's live state decides. no (matching) elgato = nil, so the
    // renderer reads the pixel buffer's own colour attachments (future 10 bit cards tag their pq frames)
    var transferHint: ContentTransfer? {
        switch settings.hdrMode {
        case .forceHDR10: return .pq
        case .forceHLG: return .hlg
        case .forceSDR: return .sdr
        case .auto:
            if isDemoMode { return .pq }
            guard hardware.matchesSelectedCapture else { return nil }
            // card tone mapping on == the card already squashed it to sdr bt.709
            if hardware.effectiveCardToneMapping { return .sdr }
            switch hardware.signal.inputTransfer {
            case .pq: return .pq
            case .hlg: return .hlg
            case .sdr, .traditionalHDR: return .sdr
            }
        }
    }

    var effectiveTransfer: ContentTransfer {
        transferHint ?? resolvedSource.transfer
    }

    var effectiveHeadroom: Double {
        settings.autoHeadroom ? max(display.currentHeadroom, 1) : settings.peakHeadroomOverride
    }

    private static let demoHDRMetadata = HDMIHDRMetadata(
        eotf: .pq, rawEOTF: 2,
        maxMasteringLuminance: 1000, minMasteringLuminance: 0.005,
        maxCLL: 1000, maxFALL: 400
    )

    func makeRenderConfiguration() -> RenderConfiguration {
        let metadata = isDemoMode ? Self.demoHDRMetadata : (hardware.matchesSelectedCapture ? hardware.signal.hdr : nil)
        return RenderConfiguration(settings: settings,
                                   transferHint: transferHint,
                                   headroom: effectiveHeadroom,
                                   hdrMetadata: metadata,
                                   frozen: isFrozen)
    }

    // auto headroom off: start the manual value where the screen is right now, not at some fixed guess
    func setAutoHeadroom(_ enabled: Bool) {
        if !enabled {
            settings.seedHeadroomOverride(fromCurrentHeadroom: max(display.currentHeadroom, 1))
        }
        settings.autoHeadroom = enabled
    }

    // MARK: derived ui state

    var hdrBadge: HDRBadgeKind {
        switch effectiveTransfer {
        case .pq: .hdr10
        case .hlg: .hlg
        case .sdr: .sdr
        }
    }

    var isElgatoActive: Bool {
        hardware.matchesSelectedCapture
    }

    // "PS5 · 4K 59.9Hz" w/o the edr readout, the live top bar puts fps there instead (edr lives in its tooltip)
    var sourceTelemetryLabel: String {
        if isDemoMode { return "Demo · 4K 60Hz · VRR" }
        var parts: [String] = []
        if isElgatoActive {
            if let name = hardware.signal.sourceName { parts.append(name) }
            if hardware.signal.cableConnected == false {
                parts.append("No HDMI")
            } else if let timing = hardware.signal.timing {
                parts.append(timing.shortLabel)
            }
        } else if let active = capture.active {
            parts.append(active.device.name)
            parts.append("\(HDMITimingInfo.resolutionLabel(width: active.format.width, height: active.format.height)) \(HDMITimingInfo.formatRefresh(active.frameRate))Hz")
        }
        if isElgatoActive && hardware.signal.isVRRActive { parts.append("VRR") }
        return parts.joined(separator: " · ")
    }

    var telemetryLabel: String {
        let source = sourceTelemetryLabel
        let edr = String(format: "EDR %.1f×", effectiveHeadroom)
        return source.isEmpty ? edr : "\(source) · \(edr)"
    }

    var videoAspect: CGSize {
        if let format = capture.active?.format {
            return CGSize(width: format.width, height: format.height)
        }
        return CGSize(width: 16, height: 9)
    }

    // what the renderer really letterboxes: the decoded frame's size, the capture format until then
    var displayAspect: CGSize {
        if resolvedSource.width > 0, resolvedSource.height > 0 {
            return CGSize(width: resolvedSource.width, height: resolvedSource.height)
        }
        return videoAspect
    }

    var idleReason: IdleReason? {
        if let rendererError { return .rendererFailed(rendererError) }
        if isDemoMode {
            return demoConnected ? nil : .noSignal
        }
        switch capture.status {
        case .permissionDenied:
            return .permission
        case .failed(let message):
            return .failed(message)
        case .searching:
            return capture.active == nil ? .noDevice : .starting
        case .idle, .requestingPermission, .starting:
            return .starting
        case .running:
            if isElgatoActive, hardware.signal.cableConnected == false {
                return .noSignal
            }
            return framesFlowing ? nil : .waitingForVideo
        }
    }

    // MARK: actions

    func toggleFreeze() {
        isFrozen.toggle()
        showToast(isFrozen ? "Frame frozen" : "Live", symbol: isFrozen ? "pause.circle.fill" : "dot.radiowaves.left.and.right")
    }

    func toggleFullScreen() {
        guard !isTransitioningFullScreen, !fullScreenRequestPending, let window else { return }
        fullScreenRequestPending = true
        // safety net: if appkit never reports back (refused toggle, no transition), unlock after 2 s
        fullScreenRequestReset?.cancel()
        fullScreenRequestReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.fullScreenRequestPending = false
            self.fullScreenRequestReset = nil
        }
        window.toggleFullScreen(nil)
    }

    private func clearFullScreenRequest() {
        fullScreenRequestPending = false
        fullScreenRequestReset?.cancel()
        fullScreenRequestReset = nil
    }

    func toggleAlwaysOnTop() {
        settings.alwaysOnTop.toggle()
        showToast(settings.alwaysOnTop ? "Pinned on top" : "Unpinned", symbol: settings.alwaysOnTop ? "pin.fill" : "pin.slash")
    }

    func toggleAspectLock() {
        settings.aspectLock.toggle()
    }

    func toggleSplitCompare() {
        settings.splitCompare.toggle()
    }

    func toggleHeatmap() {
        settings.falseColorHeatmap.toggle()
    }

    // the one place calibration animates (the hud overlay doesn't add a second animation on top)
    func toggleCalibration() {
        withAnimation(.smooth(duration: 0.35)) {
            hud.calibrationOpen.toggle()
        }
        syncMetering()
    }

    // feedback: keyboard / menu shortcuts toast, the dock button doesn't need to
    func toggleMute(feedback: Bool = false) {
        audio.isMuted.toggle()
        if feedback {
            showToast(audio.isMuted ? "Muted" : String(format: "Volume %.0f%%", audio.volume * 100),
                      symbol: audio.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
    }

    func nudgeVolume(by delta: Double) {
        audio.volume = min(max(audio.volume + delta, 0), 1)
        if audio.isMuted && delta > 0 { audio.isMuted = false }
        showToast(String(format: "Volume %.0f%%", audio.volume * 100),
                  symbol: audio.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }

    func reconnect() {
        if isDemoMode {
            setDemoConnected(true)
            return
        }
        capture.reconnect()
        audio.restart()
        hardware.pollNow()
    }

    func toggleDemoConnection() {
        guard isDemoMode else { return }
        setDemoConnected(!demoConnected)
    }

    private func setDemoConnected(_ connected: Bool) {
        guard isDemoMode else { return }
        demoConnected = connected
        if connected {
            framesFlowing = true
            lastFrameTime = ContinuousClock.now
            demoGenerator?.start()
            showToast("Simulated capture connected", symbol: "cable.connector")
        } else {
            demoGenerator?.stop()
            framesFlowing = false
            lastFrameTime = nil
            // the last live frame stays on the canvas beneath the closing iris, StageCoordinator calls
            // releaseLiveFrame() once the darkroom fully covers it
            showToast("Simulated signal disconnected", symbol: "tv.slash")
        }
        updateTrafficLights()
    }

    // drops the frozen last frame once the standby iris has fully closed over it (still standby: a connect
    // that raced the close keeps its fresh frames)
    func releaseLiveFrame() {
        if idleReason != nil {
            renderer?.enqueue { $0.clearFrame() }
        }
    }

    func setCardToneMapping(_ enabled: Bool) {
        Task {
            guard let result = await hardware.setCardToneMapping(enabled) else { return }
            if result.verified {
                showToast(enabled ? "Card tone mapping on (SDR)" : "Raw HDR10 passthrough",
                          symbol: enabled ? "circle.lefthalf.filled" : "sun.max.fill")
            } else if result.error == .identityMismatch {
                showToast("The 4K X isn't the active capture device", symbol: "exclamationmark.triangle", isError: true)
            } else if result.applied {
                showToast("Card didn't confirm the switch (Elgato Studio?)", symbol: "questionmark.circle", isError: true)
            } else {
                showToast("Couldn't switch card tone mapping: \(result.error?.description ?? "no reply")",
                          symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    func setNV12HDR(_ enabled: Bool) {
        Task {
            if !(await hardware.setNV12HDR(enabled)) {
                showToast("Card didn't take the NV12 HDR change", symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    func quitElgatoStudio() {
        hardware.quitElgatoStudio()
        showToast("Asked Elgato Studio to quit", symbol: "xmark.app")
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func takeSnapshot() {
        guard let renderer else { return }
        let format = settings.snapshotFormat
        Task {
            guard let image = await renderer.makeSnapshot(format: format) else {
                showToast("Nothing to capture yet", symbol: "camera.metering.unknown", isError: true)
                return
            }
            // the shutter only flashes once a frame was really grabbed
            flashCount += 1
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, any Error> in
                Result { try SnapshotWriter.write(image) }
            }.value
            switch result {
            case .success(let url):
                showToast("Saved \(format.label) → Pictures/PrismHDR/\(url.lastPathComponent)", symbol: "camera.aperture")
            case .failure(let error):
                showToast("Snapshot failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    func showToast(_ text: String, symbol: String, isError: Bool = false) {
        let message = ToastMessage(text: text, symbol: symbol, isError: isError)
        withAnimation(.bouncy(duration: 0.4)) { toast = message }
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled, let self, self.toast?.id == message.id else { return }
            withAnimation(.smooth(duration: 0.4)) { self.toast = nil }
        }
    }

    // MARK: window

    func attach(window: NSWindow) {
        if self.window !== window {
            self.window = window
            configure(window)
        }
        // swiftui may swap in a fresh delegate later, keep ours wrapped around whatever it uses now
        windowDelegateProxy.install(on: window)
    }

    private func configure(_ window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.backgroundColor = .black
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = NSSize(width: 820, height: 460)
        window.tabbingMode = .disallowed
        windowClosing = false
        isFullScreen = window.styleMask.contains(.fullScreen)
        if !isFullScreen {
            attachUnifiedToolbar(to: window)
        }
        window.layoutIfNeeded()
        measureTrafficLights(in: window)
        Task { @MainActor [weak self, weak window] in
            guard let self, let window else { return }
            self.measureTrafficLights(in: window)
        }

        windowDelegateProxy.onFailToEnterFullScreen = { [weak self] in self?.fullScreenTransitionFailed() }
        windowDelegateProxy.onFailToExitFullScreen = { [weak self] in self?.fullScreenTransitionFailed() }
        // aspect lock only ever shapes a live drag resize, never tiling / fill / zoom / fullscreen
        windowDelegateProxy.lockedAspect = { [weak self] in
            guard let self, self.settings.aspectLock, !self.isFullScreen, !self.isTransitioningFullScreen else { return nil }
            return self.displayAspect
        }

        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers.removeAll()
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (AppModel) -> Void) {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            })
        }
        observe(NSWindow.willEnterFullScreenNotification) { $0.willEnterFullScreen() }
        observe(NSWindow.didEnterFullScreenNotification) { $0.didEnterFullScreen() }
        observe(NSWindow.willExitFullScreenNotification) { $0.willExitFullScreen() }
        observe(NSWindow.didExitFullScreenNotification) { $0.didExitFullScreen() }
        observe(NSWindow.didChangeScreenNotification) { $0.display.update(from: $0.window?.screen) }
        observe(NSWindow.didBecomeKeyNotification) { $0.updateCursorHiding() }
        observe(NSWindow.didResignKeyNotification) { _ in NSCursor.setHiddenUntilMouseMoves(false) }
        observe(NSWindow.didChangeOcclusionStateNotification) { $0.updateWindowVisibility() }
        observe(NSWindow.didMiniaturizeNotification) { $0.updateWindowVisibility() }
        observe(NSWindow.didDeminiaturizeNotification) { $0.updateWindowVisibility() }
        observe(NSWindow.willCloseNotification) {
            $0.windowClosing = true
            $0.isWindowVisible = false
            $0.applySleepPrevention(false)
        }
        display.update(from: window.screen)
        applyWindowPreferences()
        updateTrafficLights()
        updateWindowVisibility()
    }

    private func measureTrafficLights(in window: NSWindow) {
        guard let close = window.standardWindowButton(.closeButton), let superview = close.superview else { return }
        let frame = superview.convert(close.frame, to: nil)
        let center = window.frame.height - frame.midY
        if center.isFinite, center > 0, center < 60, abs(center - trafficLightCenterY) > 0.5 { trafficLightCenterY = center }
        if let zoom = window.standardWindowButton(.zoomButton), let zoomSuperview = zoom.superview {
            let trailing = zoomSuperview.convert(zoom.frame, to: nil).maxX
            if trailing.isFinite, trailing > 0, trailing < 200, abs(trailing - trafficLightTrailingX) > 0.5 { trafficLightTrailingX = trailing }
        }
    }

    // empty unified toolbar gives the windowed frame macos's 52 pt titlebar so traffic lights sit at y ≈ 26 pt
    // + our 34 pt glass pills get proper top breathing room. detached during fullscreen so macos never pins an
    // opaque grey toolbar strip across the top of the video
    private func attachUnifiedToolbar(to window: NSWindow) {
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "PrismHDRToolbar")
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
        }
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
    }

    // the floating level fights the space transition, so it's dropped on will-enter and only comes back
    // once the window is fully windowed again
    private func willEnterFullScreen() {
        isTransitioningFullScreen = true
        guard let window else { return }
        window.level = .normal
        // drop the unified toolbar before fullscreen so macos can't pin a grey titlebar over the video
        window.toolbar = nil
        // the system's fullscreen titlebar reveal needs the real buttons
        setTrafficLights(visible: true, animated: false)
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func didEnterFullScreen() {
        clearFullScreenRequest()
        isTransitioningFullScreen = false
        isFullScreen = true
        updateCursorHiding()
        updateWindowVisibility()
    }

    private func willExitFullScreen() {
        isTransitioningFullScreen = true
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func didExitFullScreen() {
        clearFullScreenRequest()
        isTransitioningFullScreen = false
        isFullScreen = false
        if let window {
            attachUnifiedToolbar(to: window)
            window.layoutIfNeeded()
            measureTrafficLights(in: window)
        }
        applyWindowPreferences()
        updateTrafficLights()
        updateWindowVisibility()
    }

    private func fullScreenTransitionFailed() {
        clearFullScreenRequest()
        isTransitioningFullScreen = false
        isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
        if let window, !isFullScreen {
            attachUnifiedToolbar(to: window)
            window.layoutIfNeeded()
            measureTrafficLights(in: window)
        }
        applyWindowPreferences()
        updateTrafficLights()
        updateCursorHiding()
        updateWindowVisibility()
    }

    private func updateWindowVisibility() {
        let visible: Bool
        if let window, !windowClosing, !NSApp.isHidden, !window.isMiniaturized {
            visible = window.isVisible && window.occlusionState.contains(.visible)
        } else {
            visible = false
        }
        if visible != isWindowVisible { isWindowVisible = visible }
    }

    // never sets contentAspectRatio: that pinned the window to 16:9 and left 26 pt gaps when tiling / filling
    // (2507x1410 in a 2560x1410 tile). the aspect lock lives in the delegate's live resize hook instead, and
    // the video letterboxes inside the canvas at any window size
    func applyWindowPreferences() {
        guard let window, !isFullScreen, !isTransitioningFullScreen else { return }
        window.level = settings.alwaysOnTop ? .floating : .normal
        // resize increments + aspect ratio are mutually exclusive, setting one clears any old ratio
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
    }

    private func hudVisibilityChanged(_ visible: Bool) {
        updateTrafficLights()
        syncMetering()
        updateCursorHiding()
    }

    // nobody's looking at the meter while the hud is hidden, and a muted meter is just flat bars: no 30 hz
    // observation churn (+ re-rendering glass) for either
    private func syncMetering() {
        let enabled = hud.isVisible && !audio.isMuted
        if audio.meteringEnabled != enabled { audio.meteringEnabled = enabled }
    }

    // the pointer only hides in fullscreen playback w/ the hud gone, while we're the active app, the
    // window is key and the pointer is actually over it. anything else shows it
    private func updateCursorHiding() {
        guard let window else { return }
        let inside = window.frame.contains(NSEvent.mouseLocation)
        let hide = !hud.isVisible && isFullScreen && !isTransitioningFullScreen && NSApp.isActive && window.isKeyWindow && inside
        NSCursor.setHiddenUntilMouseMoves(hide)
    }

    private func updateTrafficLights() {
        setTrafficLights(visible: hud.isVisible || !framesFlowing, animated: true)
    }

    // fades the 3 buttons themselves (not their shared superview, which also hosts the titlebar's own
    // views) + hides them once they're invisible so a click can't land on a button you can't see
    private func setTrafficLights(visible: Bool, animated: Bool) {
        guard let window else { return }
        // fullscreen + transitions belong to the system's own titlebar reveal
        if !visible && (isFullScreen || isTransitioningFullScreen) { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard !buttons.isEmpty else { return }
        if visible {
            for button in buttons { button.isHidden = false }
        }
        guard animated else {
            for button in buttons {
                button.alphaValue = visible ? 1 : 0
                button.isHidden = !visible
            }
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = visible ? 0.2 : 0.45
            for button in buttons {
                button.animator().alphaValue = visible ? 1 : 0
            }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !visible, let window = self.window else { return }
                // only if nothing brought them back mid fade
                guard !(self.hud.isVisible || !self.framesFlowing), !self.isFullScreen, !self.isTransitioningFullScreen else { return }
                for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    window.standardWindowButton(type)?.isHidden = true
                }
            }
        }
    }

    // MARK: stats

    private func startStatsLoop() {
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                await self.refreshStats()
            }
        }
    }

    private func refreshStats() async {
        display.update(from: window?.screen)
        updateWindowVisibility()
        guard let renderer else { return }
        let snapshot = renderer.stats.snapshot()
        let now = ContinuousClock.now
        let elapsed = max((now - lastStatsTime) / .seconds(1), 0.001)
        lastStatsTime = now
        // drops + skips restart from zero on every capture start / format switch / reconnect
        let frames = telemetry.update(snapshot.counters, elapsedSeconds: elapsed, sessionID: capture.sessionID)
        if frames.captureFPS > 0 { lastFrameTime = now }
        let flowing = isDemoMode ? demoConnected : (lastFrameTime.map { now - $0 < .seconds(1.5) } ?? false)

        let sample = PerformanceSample(captureFPS: frames.captureFPS,
                                       renderFPS: frames.renderFPS,
                                       gpuMilliseconds: snapshot.smoothedGPUMilliseconds,
                                       latencyMilliseconds: snapshot.smoothedLatencyMilliseconds,
                                       captureDrops: frames.captureDrops,
                                       rendererSkips: frames.rendererSkips,
                                       superseded: frames.supersededFrames,
                                       skippedPresents: frames.skippedPresents)
        if sample != performance { performance = sample }
        if flowing != framesFlowing {
            framesFlowing = flowing
            updateTrafficLights()
        }
        // auto mode's sustained throughput guard (only while real video is arriving over a live hdmi link)
        let signalUp = !(isElgatoActive && hardware.signal.cableConnected == false)
        capture.reportThroughput(captureFPS: frames.captureFPS, eligible: flowing && signalUp && !terminationStarted)
        let resolved = await renderer.currentResolvedInfo()
        if resolved != resolvedSource { resolvedSource = resolved }
    }

    // MARK: termination

    var isTerminating: Bool { terminationStarted }

    // bounded quit: everything usb shares one monotonic deadline, capture / audio teardown is abandoned
    // instead of awaited, and `completion` runs exactly once (restore done or deadline hit, whichever first)
    func beginTermination(deadline: ContinuousClock.Instant, completion: @escaping @MainActor () -> Void) {
        guard !terminationStarted else { return }
        terminationStarted = true
        terminationCompletion = completion
        applySleepPrevention(false)
        // stop admitting polls + card writes right now, even mid poll
        hardware.beginShutdown()
        settingsStore.flush()
        statsTask?.cancel()
        demoGenerator?.stop()
        capture.stopNonBlocking()
        audio.stopNonBlocking()
        NSCursor.setHiddenUntilMouseMoves(false)

        let restore = settings.restoreTonemapOnQuit
        Task {
            if restore {
                let outcome = await hardware.restoreForTermination(until: deadline)
                reportRestore(outcome)
            }
            finishTermination()
        }
        Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            finishTermination()
        }
    }

    private func finishTermination() {
        guard let completion = terminationCompletion else { return }
        terminationCompletion = nil
        completion()
    }

    private func reportRestore(_ outcome: ToneMappingRestoreOutcome) {
        switch outcome {
        case .unconfirmed(let reason), .failed(let reason):
            showToast("Card tone mapping not restored: \(reason)", symbol: "exclamationmark.triangle", isError: true)
        case .notNeeded, .restored, .deviceGone:
            break
        }
    }

    // last resort from applicationWillTerminate (a path that skipped shouldTerminate). blocks at most ~1.5s
    func terminateSynchronously() {
        settingsStore.flush()
        guard !terminationStarted else { return }
        terminationStarted = true
        applySleepPrevention(false)
        demoGenerator?.stop()
        hardware.beginShutdown()
        if settings.restoreTonemapOnQuit {
            _ = hardware.restoreBlocking(timeout: .milliseconds(1500))
        }
    }
}
