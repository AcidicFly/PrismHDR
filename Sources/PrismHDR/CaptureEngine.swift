import AVFoundation
import CoreMedia
import Observation
import os
import PrismHDRCore

// ultra low latency capture. the session lives in an actor that runs on its own serial queue (session
// config + startRunning block, so they never touch the main thread). the video data output delivers on its
// own queue and the callback only parks the newest frame in the renderer's mailbox, so a slow gpu or a
// late vsync can never back up avfoundation (the display link picks the frame up at the next vsync).
// the device stays locked for configuration for the whole session: macos otherwise swaps activeFormat back
// to a preset (the 4k x's 4k144 mjpeg) right after startRunning, and a watchdog reports what the card is
// *really* sending so the ui never claims nv12 while it's actually mjpeg

// MARK: - value types the ui sees

struct CaptureDeviceInfo: Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let modelID: String
    let manufacturer: String
    let isElgato4KX: Bool
    let isContinuityCamera: Bool

    var descriptor: CaptureDeviceDescriptor {
        CaptureDeviceDescriptor(uniqueID: id, name: name, modelID: modelID)
    }

    // usb location + vid / pid parsed from the uvc unique id, ties this camera to its IOKit device
    var usbIdentity: USBCameraIdentity? { descriptor.usbIdentity }
}

struct ActiveCaptureInfo: Sendable, Equatable {
    let device: CaptureDeviceInfo
    // what the device is *actually* running (read back from activeFormat), compressed or not
    let format: CaptureFormatCandidate
    // what PrismHDR asked for. differs from format only if something swapped it behind our back
    let requestedFormat: CaptureFormatCandidate
    // read back from the device's real frame duration
    let frameRate: Double
    let outputPixelFormat: UInt32
    let candidates: [CaptureFormatCandidate]

    var isFormatOverridden: Bool { format.id != requestedFormat.id }
}

enum CaptureStatus: Equatable, Sendable {
    case idle
    case requestingPermission
    case permissionDenied
    case searching
    case starting
    case running
    case failed(String)

    var isRunning: Bool { self == .running }
}

enum CaptureServiceEvent: Sendable {
    case runtimeError(String)
    case interrupted
    case interruptionEnded
    // the device moved off the locked format / rate. restored == we put ours back (still holding the lock)
    case formatDrift(ActiveCaptureInfo, restored: Bool)
}

// MARK: - sample buffer delegate

// all stored properties are immutable + Sendable, so this NSObject subclass really is Sendable
final class VideoFrameReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    let renderer: HDRRenderer
    let stats: PipelineStats

    init(renderer: HDRRenderer, stats: PipelineStats) {
        self.renderer = renderer
        self.stats = stats
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let frame = CapturedFrame(pixelBuffer: pixelBuffer,
                                  presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                  arrivalHostTime: CACurrentMediaTime())
        // store the newest frame + return right away, presentation happens on the display link
        renderer.ingest(frame)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stats.frameDropped()
    }
}

// MARK: - session actor

actor CaptureSessionService {
    enum ServiceError: LocalizedError {
        case deviceMissing
        case cannotAddInput
        case cannotAddOutput
        case noUsableFormat
        case noRenderablePixelFormat(String)

        var errorDescription: String? {
            switch self {
            case .deviceMissing: "capture device disappeared"
            case .cannotAddInput: "couldn't attach the capture device (is another app using it exclusively?)"
            case .cannotAddOutput: "couldn't attach the video output"
            case .noUsableFormat: "the device didn't offer any usable video format"
            case .noRenderablePixelFormat(let native):
                "the \(native) format can't be converted to anything PrismHDR renders - pick another capture format"
            }
        }
    }

    private let sessionQueue = DispatchSerialQueue(label: "com.prismhdr.capture-session", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { sessionQueue.asUnownedSerialExecutor() }

    // the sample buffer callback's own queue: it only touches the renderer's lock protected mailbox
    private let outputQueue = DispatchQueue(label: "com.prismhdr.capture-output", qos: .userInteractive)
    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var receiver: VideoFrameReceiver?
    private var observers: [NSObjectProtocol] = []
    private var eventHandler: (@Sendable (CaptureServiceEvent) -> Void)?

    // held from start() until stop() (or a failed start), never just around the config block. only ever
    // touched on the actor, unsafe purely so deinit (exclusive access by then) can give the lock back
    nonisolated(unsafe) private var lockedDevice: AVCaptureDevice?
    // what start() locked the device to, the watchdog puts these back if anything moves them
    private var lockedFormat: AVCaptureDevice.Format?
    private var lockedDuration = CMTime.invalid
    private var requested: CaptureFormatCandidate?
    private var lockedRate = 0.0
    private var outputFormat: UInt32 = 0
    private var usableCandidates: [CaptureFormatCandidate] = []
    private var allCandidates: [CaptureFormatCandidate] = []
    private var formatObservations: [NSKeyValueObservation] = []
    // a device that keeps fighting us gets a few re-applies per session, then we just report the truth
    private var reapplyCount = 0
    private static let maxReapplies = 4
    private static let log = Logger(subsystem: "com.prismhdr.PrismHDR", category: "capture")

    static let decompressedFromKey = "com.apple.cmio.format_extension.decompressed_from_format_type"

    func setEventHandler(_ handler: @escaping @Sendable (CaptureServiceEvent) -> Void) {
        eventHandler = handler
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { notification in
            let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "capture runtime error"
            handler(.runtimeError(message))
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
            handler(.interrupted)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
            handler(.interruptionEnded)
        })
    }

    // MARK: discovery

    static func describe(_ device: AVCaptureDevice) -> CaptureDeviceInfo {
        let model = device.modelID
        let name = device.localizedName
        let isElgato = (model.contains("VendorID_4057") && model.contains("ProductID_155"))
            || name.localizedCaseInsensitiveContains("elgato 4k x")
        return CaptureDeviceInfo(id: device.uniqueID, name: name, modelID: model, manufacturer: device.manufacturer,
                                 isElgato4KX: isElgato, isContinuityCamera: device.isContinuityCamera)
    }

    func discoverDevices() -> [CaptureDeviceInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
        // capture cards first, the elgato on top, continuity cameras last (nobody wants their iphone here)
        return discovery.devices.map(Self.describe).sorted { lhs, rhs in
            if lhs.isElgato4KX != rhs.isElgato4KX { return lhs.isElgato4KX }
            if lhs.isContinuityCamera != rhs.isContinuityCamera { return !lhs.isContinuityCamera }
            return lhs.name < rhs.name
        }
    }

    static func candidates(for device: AVCaptureDevice) -> [CaptureFormatCandidate] {
        device.formats.enumerated().compactMap { index, format in
            let description = format.formatDescription
            guard description.mediaType == .video else { return nil }
            let dimensions = description.dimensions
            // same order as videoSupportedFrameRateRanges, the frame rate selection indexes into it
            let ranges = format.videoSupportedFrameRateRanges.map { FrameRateRange(minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate) }
            guard dimensions.width > 0, dimensions.height > 0, !ranges.isEmpty else { return nil }
            let extensions = description.extensions
            let key = CMFormatDescription.Extensions.Key(rawValue: decompressedFromKey as CFString)
            var decompressedFrom: UInt32?
            if let value = extensions[key]?.propertyListRepresentation as? NSNumber {
                decompressedFrom = value.uint32Value
            }
            return CaptureFormatCandidate(formatIndex: index,
                                          width: Int(dimensions.width),
                                          height: Int(dimensions.height),
                                          frameRateRanges: ranges,
                                          pixelFormat: description.mediaSubType.rawValue,
                                          decompressedFrom: decompressedFrom)
        }
    }

    // continuous ranges (continuity camera, some webcams) get the exact clamped rate, discrete ones (every
    // uvc card) their own endpoint, so 59.94 sources really run at 1001 / 60000
    static func frameDuration(fps: Double, candidate: CaptureFormatCandidate, format: AVCaptureDevice.Format) -> CMTime {
        let ranges = format.videoSupportedFrameRateRanges
        guard let selection = FrameRateSelector.select(fps: fps, ranges: candidate.frameRateRanges),
              ranges.indices.contains(selection.rangeIndex) else {
            return ranges.first?.minFrameDuration ?? CMTime(value: 1, timescale: 60)
        }
        let range = ranges[selection.rangeIndex]
        switch selection {
        case .fastestEnd:
            return range.minFrameDuration
        case .slowestEnd:
            return range.maxFrameDuration
        case .exact(_, let duration):
            let exact = CMTime(value: duration.value, timescale: duration.timescale)
            return CMTimeMaximum(range.minFrameDuration, CMTimeMinimum(exact, range.maxFrameDuration))
        }
    }

    // MARK: start / stop

    func start(deviceID: String,
               formatID: String?,
               target: CaptureTarget?,
               allowCompressed: Bool,
               budget: Double,
               renderer: HDRRenderer,
               stats: PipelineStats) throws -> ActiveCaptureInfo {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { throw ServiceError.deviceMissing }
        let candidates = Self.candidates(for: device)
        let usable = candidates.filter { $0.width >= 320 && $0.height >= 240 }
        let selection = formatID.map(CaptureFormatSelection.parse)
        let chosen = selection.flatMap { pick in usable.first { $0.id == pick.formatID } }
            ?? CaptureFormatRanker.best(usable, target: target, allowCompressed: allowCompressed, budget: budget)
        guard let chosen, device.formats.indices.contains(chosen.formatIndex) else { throw ServiceError.noUsableFormat }
        let rate = CaptureFormatRanker.frameRate(for: chosen, target: target, cap: selection?.frameRateCap)
        let format = device.formats[chosen.formatIndex]

        // the input is created *before* beginConfiguration: AVCaptureDeviceInput(device:) throws, and a throw
        // between begin + commit would leave the session's configuration unbalanced forever
        var newInput: AVCaptureDeviceInput?
        if input?.device.uniqueID != device.uniqueID {
            newInput = try AVCaptureDeviceInput(device: device)
        }

        // macos has no .inputPriority preset: locking the device + setting activeFormat directly is how you
        // stop the session from picking its own format. the lock now stays held for the whole session
        // (released in stop()), otherwise macos swaps the 4k x back to 4k144 mjpeg ~26 ms after start
        stopWatching()
        try acquireLock(on: device)

        let duration: CMTime
        let picked: UInt32
        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }

            if let newInput {
                if let input { session.removeInput(input) }
                input = nil
                guard session.canAddInput(newInput) else { throw ServiceError.cannotAddInput }
                session.addInput(newInput)
                input = newInput
            }
            if !session.outputs.contains(videoOutput) {
                guard session.canAddOutput(videoOutput) else { throw ServiceError.cannotAddOutput }
                session.addOutput(videoOutput)
            }

            // format + frame duration first: availableVideoPixelFormatTypes describes the *active* format,
            // reading it before this would pick an output format for whatever was active before
            device.activeFormat = format
            duration = Self.frameDuration(fps: rate, candidate: chosen, format: format)
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration

            // keep the native pixel format whenever the renderer samples it directly, so avfoundation never
            // inserts a conversion (or worse, a scaler) between the card and the gpu. nothing renderable ==
            // a recoverable error the ui shows, never a blind guess
            let available = videoOutput.availableVideoPixelFormatTypes.map { UInt32($0) }
            guard let pixelFormat = PixelFormatTraits.preferredOutputFormat(native: chosen.pixelFormat, available: available) else {
                throw ServiceError.noRenderablePixelFormat(FourCC.string(chosen.pixelFormat))
            }
            picked = pixelFormat
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: picked)]
            videoOutput.alwaysDiscardsLateVideoFrames = true

            let receiver = VideoFrameReceiver(renderer: renderer, stats: stats)
            videoOutput.setSampleBufferDelegate(receiver, queue: outputQueue)
            self.receiver = receiver
        } catch {
            // a half configured session must not keep the card locked away from everyone else
            releaseLock()
            throw error
        }

        lockedFormat = format
        lockedDuration = duration
        lockedRate = rate
        requested = chosen
        outputFormat = picked
        usableCandidates = usable
        allCandidates = candidates
        reapplyCount = 0

        if !session.isRunning {
            session.startRunning()
        }
        // starting can nudge the device back to a preset format, put ours back (we hold the lock)
        if device.activeFormat != format || device.activeVideoMinFrameDuration != duration {
            Self.log.notice("startRunning moved the device off the locked format, re-applying \(chosen.label, privacy: .public)")
            device.activeFormat = format
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
        startWatching(device)
        return makeInfo(device: device)
    }

    // rate only change inside the same format (hdmi went 60 -> 50 hz): new frame durations under the lock we
    // already hold, no session teardown. nil == can't do it in place, caller restarts
    func retime(fps: Double) -> ActiveCaptureInfo? {
        guard let device = lockedDevice, let format = lockedFormat, let requested, session.isRunning,
              device.activeFormat == format else { return nil }
        let duration = Self.frameDuration(fps: fps, candidate: requested, format: format)
        lockedDuration = duration
        lockedRate = fps
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        Self.log.info("retimed \(requested.label, privacy: .public) to \(fps, privacy: .public) fps in place")
        return makeInfo(device: device)
    }

    func stop() {
        stopWatching()
        if session.isRunning {
            session.stopRunning()
        }
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        receiver = nil
        session.beginConfiguration()
        if let input { session.removeInput(input) }
        input = nil
        session.commitConfiguration()
        releaseLock()
        lockedFormat = nil
        lockedDuration = .invalid
        requested = nil
    }

    deinit {
        lockedDevice?.unlockForConfiguration()
    }

    // MARK: device lock

    private func acquireLock(on device: AVCaptureDevice) throws {
        if let lockedDevice, lockedDevice.uniqueID == device.uniqueID { return }
        releaseLock()
        try device.lockForConfiguration()
        lockedDevice = device
    }

    private func releaseLock() {
        lockedDevice?.unlockForConfiguration()
        lockedDevice = nil
    }

    // MARK: format watchdog

    private func startWatching(_ device: AVCaptureDevice) {
        stopWatching()
        let onChange: @Sendable () -> Void = { [weak self] in
            Task { await self?.verifyLockedFormat() }
        }
        formatObservations = [
            device.observe(\.activeFormat, options: [.new]) { _, _ in onChange() },
            device.observe(\.activeVideoMinFrameDuration, options: [.new]) { _, _ in onChange() },
        ]
    }

    private func stopWatching() {
        for observation in formatObservations { observation.invalidate() }
        formatObservations.removeAll()
    }

    // anything moved the device off what we locked: log it, put ours back while we still can, and always
    // tell the engine what the card is really running now
    func verifyLockedFormat() {
        guard let device = lockedDevice, let format = lockedFormat, let requested, session.isRunning else { return }
        let formatMoved = device.activeFormat != format
        let rateMoved = device.activeVideoMinFrameDuration != lockedDuration
        guard formatMoved || rateMoved else { return }
        let actual = actualCandidate(device)
        Self.log.warning("device moved off the locked format: wanted \(requested.label, privacy: .public), now \(actual?.label ?? "unknown", privacy: .public)")
        if reapplyCount < Self.maxReapplies {
            reapplyCount += 1
            if formatMoved { device.activeFormat = format }
            device.activeVideoMinFrameDuration = lockedDuration
            device.activeVideoMaxFrameDuration = lockedDuration
        }
        let formatHeld = device.activeFormat == format
        let rateHeld = device.activeVideoMinFrameDuration == lockedDuration
        let restored = formatHeld && rateHeld
        eventHandler?(.formatDrift(makeInfo(device: device), restored: restored))
    }

    private func actualCandidate(_ device: AVCaptureDevice) -> CaptureFormatCandidate? {
        let active = device.activeFormat
        guard let index = device.formats.firstIndex(where: { $0 == active }) else { return nil }
        return allCandidates.first { $0.formatIndex == index }
    }

    private func makeInfo(device: AVCaptureDevice) -> ActiveCaptureInfo {
        let requested = requested ?? usableCandidates.first ?? CaptureFormatCandidate(formatIndex: 0, width: 0, height: 0, frameRates: [], pixelFormat: 0)
        let duration = device.activeVideoMinFrameDuration
        let actualRate = duration.isValid && duration.seconds > 0 ? 1 / duration.seconds : lockedRate
        return ActiveCaptureInfo(device: Self.describe(device),
                                 format: actualCandidate(device) ?? requested,
                                 requestedFormat: requested,
                                 frameRate: actualRate,
                                 outputPixelFormat: outputFormat,
                                 candidates: usableCandidates)
    }

    var isRunning: Bool { session.isRunning }
}

// MARK: - observable engine

struct CaptureNotice: Sendable {
    let text: String
    let symbol: String
    let isError: Bool
}

@MainActor
@Observable
final class CaptureEngine {
    private(set) var status: CaptureStatus = .idle
    private(set) var devices: [CaptureDeviceInfo] = []
    private(set) var active: ActiveCaptureInfo?
    private(set) var target: CaptureTarget?
    // bumps on every start, format switch, in place retime, reconnect + detected format drift. the
    // telemetry resets its per session drop / skip counters on it
    private(set) var sessionID = 0
    // set once auto mode stepped down bc the link couldn't keep up: what really arrived, in bytes/s
    private(set) var observedBandwidth: Double?

    // nil == auto match
    var formatSelectionID: String? {
        didSet {
            guard formatSelectionID != oldValue else { return }
            onPreferencesChanged?(formatSelectionID, preferredDeviceID)
            resetAutoState()
            restart()
        }
    }

    var preferredDeviceID: String? {
        didSet {
            guard preferredDeviceID != oldValue else { return }
            onPreferencesChanged?(formatSelectionID, preferredDeviceID)
            resetAutoState()
            restart()
        }
    }

    // auto only picks mjpeg w/ this on
    var allowCompressedAuto: Bool {
        didSet {
            guard allowCompressedAuto != oldValue else { return }
            resetAutoState()
            reconcileTarget()
        }
    }

    @ObservationIgnored var onPreferencesChanged: ((String?, String?) -> Void)?
    @ObservationIgnored var onActiveDeviceChanged: ((CaptureDeviceInfo?) -> Void)?
    @ObservationIgnored var onNotice: ((CaptureNotice) -> Void)?

    @ObservationIgnored private let service = CaptureSessionService()
    @ObservationIgnored private let renderer: HDRRenderer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var verifyTask: Task<Void, Never>?
    // bumped by every restart + stop: any async step that comes back to a different generation drops its
    // result on the floor instead of resurrecting a session somebody already moved on from
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var desiredRunning = false
    @ObservationIgnored private var throughputGuard = ThroughputGuard()

    var formats: [CaptureFormatCandidate] { active?.candidates ?? [] }

    var activeDevice: CaptureDeviceInfo? { active?.device }

    private var bandwidthBudget: Double {
        observedBandwidth ?? CaptureBandwidth.uncompressedBudgetBytesPerSecond
    }

    init(renderer: HDRRenderer?, formatSelectionID: String?, preferredDeviceID: String?, allowCompressedAuto: Bool) {
        self.renderer = renderer
        self.formatSelectionID = formatSelectionID
        self.preferredDeviceID = preferredDeviceID
        self.allowCompressedAuto = allowCompressedAuto
    }

    func start() {
        desiredRunning = true
        guard observers.isEmpty else {
            restart()
            return
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deviceListChanged() }
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] notification in
            let uniqueID = (notification.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated { self?.deviceDisconnected(uniqueID: uniqueID) }
        })
        Task { [weak self, service] in
            await service.setEventHandler { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
        }
        restart()
    }

    func restart() {
        guard desiredRunning else { return }
        generation += 1
        let generation = generation
        retryTask?.cancel()
        retryTask = nil
        verifyTask?.cancel()
        verifyTask = nil
        startTask?.cancel()
        startTask = Task { await self.run(generation: generation) }
    }

    // user asked for it (menu / cmd-r): a clean slate for auto mode too
    func reconnect() {
        resetAutoState()
        restart()
    }

    func stop() async {
        invalidate()
        await service.stop()
        finishStop()
    }

    // quit path: never waits on avfoundation's teardown (stopRunning can block for a good while on a
    // wedged usb device). the process is about to go away anyway
    func stopNonBlocking() {
        invalidate()
        let service = service
        Task.detached { await service.stop() }
        finishStop()
    }

    private func invalidate() {
        desiredRunning = false
        generation += 1
        startTask?.cancel()
        startTask = nil
        retryTask?.cancel()
        retryTask = nil
        verifyTask?.cancel()
        verifyTask = nil
    }

    private func finishStop() {
        if active != nil {
            active = nil
            onActiveDeviceChanged?(nil)
        }
        status = .idle
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && desiredRunning
    }

    // new source / device / user choice: forget the throughput guard's step down + let it fire again
    private func resetAutoState() {
        observedBandwidth = nil
        throughputGuard.rearm()
    }

    // auto mode re-picks the format whenever the hdmi side changes resolution / refresh. refresh readouts
    // that only wobble (59.93 <-> 59.99) are the same mode and never touch the session
    func updateTarget(from timing: HDMITimingInfo?) {
        let newTarget = timing.map { CaptureTarget(width: $0.hActive, height: $0.vActive, frameRate: $0.refreshHz) }
        if let newTarget, newTarget.isSameMode(as: target) { return }
        guard newTarget != target else { return }
        target = newTarget
        resetAutoState()
        reconcileTarget()
    }

    private func reconcileTarget() {
        guard formatSelectionID == nil, let active, status.isRunning else { return }
        let decision = CaptureRetunePolicy.decide(activeFormatID: active.requestedFormat.id,
                                                  activeFrameRate: active.frameRate,
                                                  candidates: active.candidates,
                                                  target: target,
                                                  allowCompressed: allowCompressedAuto,
                                                  budget: bandwidthBudget)
        switch decision {
        case .keep:
            break
        case .restart:
            restart()
        case .retime(let fps):
            retime(to: fps)
        }
    }

    // same format, new rate: the service still holds the device lock, so it's just new frame durations
    private func retime(to fps: Double) {
        let generation = generation
        let service = service
        startTask?.cancel()
        startTask = Task {
            let info = await service.retime(fps: fps)
            guard self.isCurrent(generation) else { return }
            guard let info else {
                self.restart()
                return
            }
            self.active = info
            self.beginSession()
        }
    }

    // a fresh capture session is live: new telemetry baseline + throughput guard settle window
    private func beginSession() {
        sessionID += 1
        throughputGuard.startSession(at: ProcessInfo.processInfo.systemUptime)
    }

    // fed by the stats loop: auto mode steps down once if the card keeps delivering < 90% of the locked rate
    func reportThroughput(captureFPS: Double, eligible: Bool) {
        guard formatSelectionID == nil, eligible, let active, status.isRunning else { return }
        let verdict = throughputGuard.observe(captureFPS: captureFPS, targetFPS: active.frameRate,
                                              at: ProcessInfo.processInfo.systemUptime)
        guard case .stepDown(let observed) = verdict else { return }
        guard let step = ThroughputGuard.stepDownFormat(from: active.format, observedFPS: observed,
                                                        candidates: active.candidates, target: target) else { return }
        observedBandwidth = step.budget
        let from = "\(HDMITimingInfo.resolutionLabel(width: active.format.width, height: active.format.height)) \(active.format.encodingLabel)"
        let to = "\(HDMITimingInfo.resolutionLabel(width: step.format.width, height: step.format.height)) \(HDMITimingInfo.formatRefresh(CaptureFormatRanker.frameRate(for: step.format, target: target))) \(step.format.encodingLabel)"
        onNotice?(CaptureNotice(text: String(format: "USB only delivered %.0f fps at %@ · switched to %@ uncompressed", observed, from, to),
                                symbol: "gauge.with.dots.needle.33percent", isError: false))
        restart()
    }

    // MARK: internals

    private func pickDevice(from found: [CaptureDeviceInfo]) -> CaptureDeviceInfo? {
        found.first { $0.id == preferredDeviceID } ?? found.first
    }

    private func run(generation: Int) async {
        guard let renderer else {
            status = .failed("metal renderer unavailable")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            status = .requestingPermission
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard isCurrent(generation) else { return }
            guard granted else {
                status = .permissionDenied
                return
            }
        default:
            status = .permissionDenied
            return
        }
        guard isCurrent(generation) else { return }

        status = .searching
        let found = await service.discoverDevices()
        guard isCurrent(generation) else { return }
        devices = found
        guard let device = pickDevice(from: found) else {
            if active != nil {
                active = nil
                onActiveDeviceChanged?(nil)
            }
            renderer.enqueue { $0.clearFrame() }
            status = .searching
            return
        }

        status = .starting
        // the hdmi timing can change while the session spins up, remember what this start was built for
        let requestedTarget = target
        do {
            let info = try await service.start(deviceID: device.id,
                                               formatID: formatSelectionID,
                                               target: requestedTarget,
                                               allowCompressed: allowCompressedAuto,
                                               budget: bandwidthBudget,
                                               renderer: renderer,
                                               stats: renderer.stats)
            guard isCurrent(generation) else {
                // stopped while starting: don't leave a session running nobody owns
                if !desiredRunning { await service.stop() }
                return
            }
            let deviceChanged = active?.device != info.device
            active = info
            status = .running
            beginSession()
            if deviceChanged { onActiveDeviceChanged?(info.device) }
            scheduleFormatVerification(generation: generation)
            if target != requestedTarget {
                reconcileTarget()
            }
        } catch {
            guard isCurrent(generation) else { return }
            status = .failed(error.localizedDescription)
            if active != nil {
                active = nil
                onActiveDeviceChanged?(nil)
            }
        }
    }

    // belt + braces next to the kvo watchdog: the silent mjpeg swap was seen ~26 ms after start, so check
    // shortly after + once more when things have settled
    private func scheduleFormatVerification(generation: Int) {
        verifyTask?.cancel()
        let service = service
        verifyTask = Task {
            for delay in [Duration.milliseconds(300), .milliseconds(1500)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, self.isCurrent(generation) else { return }
                await service.verifyLockedFormat()
            }
        }
    }

    private func deviceListChanged() {
        guard desiredRunning else { return }
        // a device showing up while we're idle / searching is the hotplug reconnect path
        if !status.isRunning || active == nil {
            restart()
            return
        }
        let generation = generation
        Task {
            let found = await service.discoverDevices()
            guard self.isCurrent(generation) else { return }
            self.devices = found
            // the elgato came back while a fallback camera is running: go back to it
            if let wanted = self.pickDevice(from: found), wanted.id != self.active?.device.id {
                self.resetAutoState()
                self.restart()
            }
        }
    }

    private func deviceDisconnected(uniqueID: String?) {
        guard desiredRunning else { return }
        guard let active, uniqueID == nil || uniqueID == active.device.id else {
            deviceListChanged()
            return
        }
        self.active = nil
        onActiveDeviceChanged?(nil)
        renderer?.enqueue { $0.clearFrame() }
        resetAutoState()
        // invalidate whatever start is in flight, then restart once the old session is down
        generation += 1
        let generation = generation
        startTask?.cancel()
        retryTask?.cancel()
        verifyTask?.cancel()
        let service = service
        startTask = Task {
            await service.stop()
            guard self.isCurrent(generation) else { return }
            self.restart()
        }
    }

    private func handle(_ event: CaptureServiceEvent) {
        guard desiredRunning else { return }
        switch event {
        case .runtimeError(let message):
            status = .failed(message)
            // usb hiccups usually clear up on a fresh start
            let generation = generation
            retryTask?.cancel()
            retryTask = Task {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, self.isCurrent(generation) else { return }
                self.restart()
            }
        case .interrupted:
            status = .starting
        case .interruptionEnded:
            restart()
        case .formatDrift(let info, let restored):
            // only for the session that's live right now, a late event from an older one is noise
            guard let active, status.isRunning, info.device.id == active.device.id,
                  info.requestedFormat.id == active.requestedFormat.id else { return }
            guard info != active else { return }
            self.active = info
            beginSession()
            if !restored {
                onNotice?(CaptureNotice(text: "Card switched itself to \(info.format.label) · couldn't restore \(info.requestedFormat.label)",
                                        symbol: "exclamationmark.triangle", isError: true))
            }
        }
    }
}
