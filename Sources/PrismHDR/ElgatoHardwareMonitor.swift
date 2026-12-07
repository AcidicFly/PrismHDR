import AppKit
import CElgatoUSB
import Observation
import PrismHDRCore

// polls the 4k x over usb every ~1.5s and publishes the live hdmi state for the ui + renderer
//
// all usb work happens on the controller actor's own queue, this class just schedules polls and merges the
// results. it's scoped to the card the capture session is actually using (same usb location), so a second
// card / an unrelated camera never feeds this one's timing + hdr metadata to the renderer or gets written to.
// it also watches for elgato studio, which shares the card's single at mailbox: while it runs nothing here
// writes to the card or trusts a reply enough to record a baseline

@MainActor
@Observable
final class ElgatoHardwareMonitor {
    static let studioBundleIDs: Set<String> = ["com.elgato.studio", "com.elgato.4KCaptureUtility", "com.elgato.GameCaptureHD"]

    // which card the capture session uses: none (not an elgato), any (couldn't tell the usb location), or
    // exactly the one at this location
    enum CaptureSelection: Equatable {
        case none
        case anyCard
        case location(UInt32)
    }

    private(set) var isDevicePresent = false
    private(set) var deviceInfo: ElgatoDeviceInfo?
    private(set) var firmware: String?
    private(set) var signal = HDMISignalState.unknown
    private(set) var raw = ElgatoRawPackets()
    // verified card state: only flips after two matching reads (or a verified write readback)
    private(set) var cardToneMappingEnabled: Bool?
    private(set) var hdr2sdrEngaged: Bool?
    // the card's own setting before we first touched it (this enumeration)
    private(set) var originalToneMappingState: Bool?
    private(set) var nv12HDREnabled: Bool?
    private(set) var isApplyingToneMapping = false
    private(set) var elgatoStudioRunning = false
    private(set) var lastErrors: [String] = []
    private(set) var lastPoll: Date?
    private(set) var selection: CaptureSelection = .none

    // the three tone mapping states, kept apart on purpose:
    //   requested: what the user / auto disable asked for
    //   applied:   what the card acked (the SET went thru), not proof it took
    //   verified:  cardToneMappingEnabled, a readback that agreed w/ itself
    private(set) var requestedToneMapping: Bool?
    private(set) var appliedToneMapping: Bool?
    // a write happened that quit still has to undo (cleared only by a verified restore)
    private(set) var restorePending = false

    @ObservationIgnored let controller = Elgato4KXController()
    @ObservationIgnored var shouldAutoDisableToneMapping: () -> Bool = { false }
    @ObservationIgnored var shouldCaptureBaseline: () -> Bool = { true }
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var hotplugMonitor: OpaquePointer?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var pendingToneReading: Bool?
    // registry ids (enumerations) auto disable already ran for, a replugged card gets a fresh go
    @ObservationIgnored private var autoDisableAttempted: Set<UInt64> = []
    @ObservationIgnored private var wakeRequested = false
    @ObservationIgnored private var shuttingDown = false

    // effective state for the renderer: a verified read, else what the card acked, else the card's factory
    // default (tone mapping on) so we never mis-decode an sdr picture as pq. never just "what we asked for"
    var effectiveCardToneMapping: Bool {
        cardToneMappingEnabled ?? appliedToneMapping ?? true
    }

    var hasConfirmedOriginalState: Bool { originalToneMappingState != nil }

    // the polled card is the one the capture session is showing, so its telemetry applies to the picture
    var matchesSelectedCapture: Bool {
        guard let deviceInfo, isDevicePresent else { return false }
        switch selection {
        case .none: return false
        case .anyCard: return true
        case .location(let location): return deviceInfo.locationID == location
        }
    }

    // MARK: lifecycle

    func start() {
        guard pollTask == nil, !shuttingDown else { return }
        refreshStudioState()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshStudioState() }
            })
        }
        installHotplugMonitor()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.shuttingDown else { return }
                await self.pollOnce()
                await self.sleep(seconds: self.isDevicePresent ? 1.5 : 3)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        if let hotplugMonitor {
            // the monitor lives on the main queue, which is where we are
            celgato_usb_monitor_destroy(hotplugMonitor)
        }
        hotplugMonitor = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // quit: stop admitting polls + writes *now*. the gate is lock based, so an in flight poll on the usb
    // queue sees its deadline expire at its next check instead of the quit waiting behind it
    func beginShutdown() {
        shuttingDown = true
        controller.gate.beginShutdown()
        stop()
    }

    // which physical card the capture session uses (from its uvc unique id)
    func selectCaptureDevice(_ device: CaptureDeviceInfo?) {
        let newSelection: CaptureSelection
        if let device, device.isElgato4KX {
            if let location = device.usbIdentity?.locationID, location != 0 {
                newSelection = .location(location)
            } else {
                newSelection = .anyCard
            }
        } else {
            newSelection = .none
        }
        guard newSelection != selection else { return }
        selection = newSelection
        let location: UInt32?
        if case .location(let value) = newSelection { location = value } else { location = nil }
        Task { await controller.setPreferredLocation(location) }
        pollNow()
    }

    // interruptible sleep so hotplug events can trigger an immediate poll. plain short naps + a flag
    // instead of a stored continuation, so a stale timer can never wake the *next* sleep early
    private func sleep(seconds: Double) async {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline, !wakeRequested, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(120))
        }
        wakeRequested = false
    }

    func pollNow() {
        wakeRequested = true
    }

    private func installHotplugMonitor() {
        let pids = Elgato4KXController.knownProductIDs
        hotplugMonitor = pids.withUnsafeBufferPointer { buffer in
            celgato_usb_monitor_create(Elgato4KXController.vendorID, buffer.baseAddress!, buffer.count, DispatchQueue.main) { [weak self] arrived, _, registryID in
                MainActor.assumeIsolated {
                    self?.handleHotplug(arrived: arrived, registryID: registryID)
                }
            }
        }
    }

    private func handleHotplug(arrived: Bool, registryID: UInt64) {
        // a removal we can't attribute (id 0) or of the card we're talking to: drop its state right away
        if !arrived, registryID == 0 || registryID == deviceInfo?.registryEntryID {
            deviceGone()
            Task { await controller.deviceDetached() }
        }
        // re-enumeration takes a moment, the poll loop's presence check handles the rest
        pollNow()
    }

    private func deviceGone() {
        if isDevicePresent { isDevicePresent = false }
        if deviceInfo != nil { deviceInfo = nil }
        if signal != .unknown { signal = .unknown }
        cardToneMappingEnabled = nil
        hdr2sdrEngaged = nil
        pendingToneReading = nil
        originalToneMappingState = nil
        appliedToneMapping = nil
        requestedToneMapping = nil
        nv12HDREnabled = nil
    }

    // MARK: polling

    private func pollOnce() async {
        let present = await controller.isDevicePresent()
        guard !shuttingDown else { return }
        guard present else {
            await controller.deviceDetached()
            guard !shuttingDown else { return }
            deviceGone()
            restorePending = await controller.hasPendingRestore
            return
        }
        if !isDevicePresent { isDevicePresent = true }

        let snapshot = await controller.readSnapshot()
        guard !shuttingDown else { return }
        apply(snapshot)
        await captureBaselineIfNeeded()
        await autoDisableToneMappingIfNeeded()
    }

    private func apply(_ snapshot: ElgatoSnapshot) {
        lastPoll = snapshot.timestamp
        lastErrors = snapshot.errors
        if let device = snapshot.device, device != deviceInfo {
            if device.registryEntryID != deviceInfo?.registryEntryID {
                // a different enumeration (replug / other card): nothing we knew about the old one holds
                deviceGone()
                isDevicePresent = true
            }
            deviceInfo = device
        }
        if let firmware = snapshot.firmware, firmware != self.firmware { self.firmware = firmware }

        // merge: a command that failed this round (studio collision etc) keeps last round's value
        // instead of flickering the ui to "unknown"
        var merged = signal
        if let value = snapshot.signal.cableConnected { merged.cableConnected = value }
        if merged.cableConnected == false {
            merged.videoStable = false
            merged.timing = nil
            merged.hdr = nil
            merged.avi = nil
            merged.spd = nil
            merged.vtem = nil
        } else {
            if let value = snapshot.signal.videoStable { merged.videoStable = value }
            if !snapshot.raw.timing.isEmpty { merged.timing = snapshot.signal.timing }
            if !snapshot.raw.drm.isEmpty { merged.hdr = snapshot.signal.hdr }
            if !snapshot.raw.avi.isEmpty { merged.avi = snapshot.signal.avi }
            if !snapshot.raw.spd.isEmpty { merged.spd = snapshot.signal.spd }
            if !snapshot.raw.vtem.isEmpty { merged.vtem = snapshot.signal.vtem }
        }
        if merged != signal { signal = merged }

        var mergedRaw = raw
        if !snapshot.raw.timing.isEmpty { mergedRaw.timing = snapshot.raw.timing }
        if !snapshot.raw.drm.isEmpty { mergedRaw.drm = snapshot.raw.drm }
        if !snapshot.raw.avi.isEmpty { mergedRaw.avi = snapshot.raw.avi }
        if !snapshot.raw.spd.isEmpty { mergedRaw.spd = snapshot.raw.spd }
        if !snapshot.raw.vtem.isEmpty { mergedRaw.vtem = snapshot.raw.vtem }
        if !snapshot.raw.colorRange.isEmpty { mergedRaw.colorRange = snapshot.raw.colorRange }
        if mergedRaw != raw { raw = mergedRaw }

        if let engaged = snapshot.hdr2sdrEngaged, engaged != hdr2sdrEngaged { hdr2sdrEngaged = engaged }

        // tone mapping state only flips after two matching reads in a row, since a single stray reply
        // from elgato studio's own polling could otherwise toggle the whole decode pipeline
        if let reading = snapshot.cardToneMappingEnabled {
            if reading == pendingToneReading || cardToneMappingEnabled == nil && !elgatoStudioRunning {
                if cardToneMappingEnabled != reading { cardToneMappingEnabled = reading }
            }
            pendingToneReading = reading
        }
    }

    // read only: remember the card's setting the first time we see an enumeration, so quit can put it
    // back. skipped while elgato studio runs (its polling makes single replies untrustworthy)
    private func captureBaselineIfNeeded() async {
        guard originalToneMappingState == nil, !elgatoStudioRunning, matchesSelectedCapture,
              shouldCaptureBaseline(), let identity = deviceInfo?.identity else { return }
        do {
            let value = try await controller.captureBaselineIfNeeded(expectedIdentity: identity)
            guard !shuttingDown, deviceInfo?.identity == identity else { return }
            originalToneMappingState = value
            if cardToneMappingEnabled == nil {
                cardToneMappingEnabled = value
                pendingToneReading = value
            }
        } catch {
            // try again next poll
        }
    }

    private func autoDisableToneMappingIfNeeded() async {
        guard !elgatoStudioRunning, matchesSelectedCapture, shouldAutoDisableToneMapping(),
              let device = deviceInfo, !autoDisableAttempted.contains(device.registryEntryID),
              cardToneMappingEnabled != nil else { return }
        autoDisableAttempted.insert(device.registryEntryID)
        if cardToneMappingEnabled == true {
            _ = await setCardToneMapping(false)
        }
    }

    // MARK: commands

    // returns the write's full result so the caller can say exactly what happened (or didn't)
    @discardableResult
    func setCardToneMapping(_ enabled: Bool) async -> ToneMappingWriteResult? {
        guard !isApplyingToneMapping, !shuttingDown else { return nil }
        guard matchesSelectedCapture, let identity = deviceInfo?.identity else {
            var result = ToneMappingWriteResult(requested: enabled)
            result.error = .identityMismatch
            return result
        }
        isApplyingToneMapping = true
        defer { isApplyingToneMapping = false }
        requestedToneMapping = enabled
        // baseline only when it can be trusted (no studio cross talk) + the user wants quit to restore
        let captureBaseline = !elgatoStudioRunning && shouldCaptureBaseline()
        let result = await controller.applyToneMapping(enabled, expectedIdentity: identity, captureBaseline: captureBaseline)
        guard deviceInfo?.identity == identity else { return result }
        if result.applied {
            appliedToneMapping = enabled
        }
        if let baseline = result.baseline, originalToneMappingState == nil {
            originalToneMappingState = baseline
        }
        if let readBack = result.readBack {
            cardToneMappingEnabled = readBack
            pendingToneReading = readBack
        } else if result.applied {
            // acked but unconfirmed: the old verified value is stale now, let the next polls re-verify
            cardToneMappingEnabled = nil
            pendingToneReading = nil
        }
        if let error = result.error {
            lastErrors = ["hdr2sdr: \(error.description)"]
        }
        restorePending = await controller.hasPendingRestore
        return result
    }

    func setNV12HDR(_ enabled: Bool) async -> Bool {
        guard !shuttingDown, matchesSelectedCapture, let identity = deviceInfo?.identity else { return false }
        do {
            try await controller.setNV12HDR(enabled: enabled, expectedIdentity: identity)
            nv12HDREnabled = enabled
            return true
        } catch {
            lastErrors = ["nv12 hdr: \(error.description)"]
            return false
        }
    }

    // MARK: termination

    // puts every card we changed back, verified, within the given monotonic deadline
    func restoreForTermination(until deadline: ContinuousClock.Instant) async -> ToneMappingRestoreOutcome {
        let outcome = await controller.restoreBaselines(until: deadline)
        restorePending = await controller.hasPendingRestore
        return outcome
    }

    // last resort for applicationWillTerminate (no await possible): blocks at most `timeout`
    func restoreBlocking(timeout: Duration) -> ToneMappingRestoreOutcome? {
        let deadline = ContinuousClock.now + timeout
        return controller.performBlocking(timeout: timeout + .milliseconds(100)) { controller in
            controller.restoreBaselines(until: deadline)
        }
    }

    // MARK: elgato studio

    private func refreshStudioState() {
        let running = NSWorkspace.shared.runningApplications.contains(where: Self.isElgatoStudio)
        if running != elgatoStudioRunning { elgatoStudioRunning = running }
    }

    private static func isElgatoStudio(_ app: NSRunningApplication) -> Bool {
        if let id = app.bundleIdentifier, studioBundleIDs.contains(id) { return true }
        return app.localizedName == "Elgato Studio"
    }

    func quitElgatoStudio() {
        for app in NSWorkspace.shared.runningApplications where Self.isElgatoStudio(app) {
            app.terminate()
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            self.refreshStudioState()
        }
    }
}
