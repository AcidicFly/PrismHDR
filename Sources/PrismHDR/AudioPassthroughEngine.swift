import AVFoundation
import CoreMedia
import Observation
import os
import PrismHDRCore

// hdmi audio passthrough from the card's usb audio interface to the default output
//
// AVCaptureAudioPreviewOutput does the actual monitoring: it handles the usb clock vs output clock drift
// + resampling internally, which is exactly where diy AVAudioEngine bridges between two devices crackle
// a separate AVCaptureAudioDataOutput feeds the stereo rms / peak meters. its own capture session, so
// audio hiccups never stall or reconfigure the video session
//
// the audio is strictly the *selected capture device's own* interface (AudioDeviceMatcher): no camera, a
// camera w/o its own audio, or the card unplugged == silence, never some random mic on the speakers

// MARK: - metering

struct AudioLevels: Sendable, Equatable {
    var leftRMS: Float = 0
    var rightRMS: Float = 0
    var leftPeak: Float = 0
    var rightPeak: Float = 0

    static let silent = AudioLevels()
}

final class AudioLevelMeter: Sendable {
    private struct State: Sendable {
        var levels = AudioLevels()
        var lastUpdate: ContinuousClock.Instant?
    }

    // nothing new for this long == the audio stopped, report silence so the bars fall back to 0
    static let staleAfter: Duration = .milliseconds(150)

    private let state = OSAllocatedUnfairLock(initialState: State())

    func publish(_ levels: AudioLevels) {
        let now = ContinuousClock.now
        state.withLock { current in
            // keep the loudest peak since the last read so short transients still show up
            current.levels.leftRMS = levels.leftRMS
            current.levels.rightRMS = levels.rightRMS
            current.levels.leftPeak = max(current.levels.leftPeak, levels.leftPeak)
            current.levels.rightPeak = max(current.levels.rightPeak, levels.rightPeak)
            current.lastUpdate = now
        }
    }

    // read + reset the peak accumulator. stale samples read as silence instead of freezing the bars
    func consume() -> AudioLevels {
        let now = ContinuousClock.now
        return state.withLock { current in
            guard let last = current.lastUpdate, now - last <= Self.staleAfter else {
                current.levels = .silent
                return .silent
            }
            let value = current.levels
            current.levels.leftPeak = 0
            current.levels.rightPeak = 0
            return value
        }
    }

    func reset() {
        state.withLock { $0 = State() }
    }
}

final class AudioLevelReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    let meter: AudioLevelMeter

    init(meter: AudioLevelMeter) {
        self.meter = meter
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let format = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        do {
            try sampleBuffer.withAudioBufferList { buffers, _ in
                if let levels = Self.measure(buffers, asbd: asbd) {
                    meter.publish(levels)
                }
            }
        } catch {
            // a malformed buffer just means one missed meter update, nothing to do
        }
    }

    // we ask for float32 (audioSettings), but the output only honours that once it's connected, so this
    // still copes w/ whatever the usb engine hands over: float32 / float64 / int8-32 / packed int24, low or
    // high aligned, interleaved or not. the frame stride always comes from the asbd's own mBytesPerFrame
    static func measure(_ buffers: UnsafeMutableAudioBufferListPointer, asbd: AudioStreamBasicDescription) -> AudioLevels? {
        let flags = asbd.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = flags & kAudioFormatFlagIsNonInterleaved != 0
        let alignedHigh = flags & kAudioFormatFlagIsAlignedHigh != 0
        let bits = Int(asbd.mBitsPerChannel)
        let channelsPerFrame = max(Int(asbd.mChannelsPerFrame), 1)
        // for non interleaved audio every buffer is one channel, and mBytesPerFrame describes one buffer
        let channelsPerBuffer = nonInterleaved ? 1 : channelsPerFrame
        let frameStride = asbd.mBytesPerFrame > 0 ? Int(asbd.mBytesPerFrame) : channelsPerBuffer * max(bits / 8, 1)
        let sampleWidth = frameStride / channelsPerBuffer
        guard frameStride > 0, sampleWidth > 0 else { return nil }
        if isFloat {
            guard sampleWidth == 4 || sampleWidth == 8 else { return nil }
        } else {
            guard (1...4).contains(sampleWidth) else { return nil }
        }

        func sample(_ data: UnsafeRawPointer, at offset: Int) -> Float {
            if isFloat {
                return sampleWidth == 8
                    ? Float(data.loadUnaligned(fromByteOffset: offset, as: Double.self))
                    : data.loadUnaligned(fromByteOffset: offset, as: Float.self)
            }
            switch sampleWidth {
            case 1:
                return (Float(data.load(fromByteOffset: offset, as: UInt8.self)) - 128) / 128
            case 2:
                return Float(data.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32768
            case 3:
                let b0 = Int32(data.load(fromByteOffset: offset, as: UInt8.self))
                let b1 = Int32(data.load(fromByteOffset: offset + 1, as: UInt8.self))
                let b2 = Int32(data.load(fromByteOffset: offset + 2, as: Int8.self))
                return Float(b2 << 16 | b1 << 8 | b0) / 8_388_608
            default:
                let raw = data.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                // 24 bit in a 4 byte container sits in the low bytes unless it's flagged aligned high
                let shift = (bits > 0 && bits < 32 && !alignedHigh) ? 32 - bits : 0
                return Float(raw &<< Int32(shift)) / 2_147_483_648
            }
        }

        var sumSquares: [Float] = [0, 0]
        var peaks: [Float] = [0, 0]
        var frames = 0

        func accumulate(_ data: UnsafeRawPointer, byteCount: Int, channelInBuffer: Int, channel: Int) {
            let count = byteCount / frameStride
            frames = max(frames, count)
            var sum: Float = 0
            var peak: Float = 0
            let channelOffset = channelInBuffer * sampleWidth
            for index in 0..<count {
                let value = sample(data, at: index * frameStride + channelOffset)
                sum += value * value
                peak = max(peak, abs(value))
            }
            sumSquares[channel] += sum
            peaks[channel] = max(peaks[channel], peak)
        }

        if nonInterleaved {
            for (index, buffer) in buffers.enumerated() where index < 2 {
                guard let data = buffer.mData else { continue }
                accumulate(UnsafeRawPointer(data), byteCount: Int(buffer.mDataByteSize), channelInBuffer: 0, channel: index)
            }
            if buffers.count == 1 {
                sumSquares[1] = sumSquares[0]
                peaks[1] = peaks[0]
            }
        } else if let buffer = buffers.first, let data = buffer.mData {
            let channels = min(channelsPerBuffer, 2)
            for channel in 0..<channels {
                accumulate(UnsafeRawPointer(data), byteCount: Int(buffer.mDataByteSize), channelInBuffer: channel, channel: channel)
            }
            if channels == 1 {
                sumSquares[1] = sumSquares[0]
                peaks[1] = peaks[0]
            }
        }

        guard frames > 0 else { return nil }
        return AudioLevels(leftRMS: (sumSquares[0] / Float(frames)).squareRoot(),
                           rightRMS: (sumSquares[1] / Float(frames)).squareRoot(),
                           leftPeak: peaks[0],
                           rightPeak: peaks[1])
    }
}

// MARK: - session actor

enum AudioServiceEvent: Sendable {
    case runtimeError(String)
}

actor AudioCaptureService {
    enum ServiceError: LocalizedError {
        case noAudioDevice
        case cannotAttach

        var errorDescription: String? {
            switch self {
            case .noAudioDevice: "the capture device has no audio interface of its own"
            case .cannotAttach: "couldn't attach the audio device"
            }
        }
    }

    struct StartResult: Sendable {
        let deviceID: String
        let name: String
        // the monitor output is in the session, connected, and the session really runs
        let monitoring: Bool
    }

    private let sessionQueue = DispatchSerialQueue(label: "com.prismhdr.audio-session", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { sessionQueue.asUnownedSerialExecutor() }

    private let meterQueue = DispatchQueue(label: "com.prismhdr.audio-meter", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let preview = AVCaptureAudioPreviewOutput()
    private let dataOutput = AVCaptureAudioDataOutput()
    private var input: AVCaptureDeviceInput?
    private var receiver: AudioLevelReceiver?
    private var observers: [NSObjectProtocol] = []

    func setEventHandler(_ handler: @escaping @Sendable (AudioServiceEvent) -> Void) {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { notification in
            let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "audio runtime error"
            handler(.runtimeError(message))
        })
    }

    // only the video device's *own* audio: avfoundation's physical link first, then the same usb vid:pid
    // (+ serial when there are two cards), then an identical name. nothing == nil, never a fallback mic
    static func findDevice(for video: CaptureDeviceDescriptor, usbSerial: String?) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        let devices = discovery.devices
        let linked = Set((AVCaptureDevice(uniqueID: video.uniqueID)?.linkedDevices ?? []).map(\.uniqueID))
        let candidates = devices.map {
            AudioDeviceCandidate(uniqueID: $0.uniqueID, name: $0.localizedName, modelID: $0.modelID, isLinked: linked.contains($0.uniqueID))
        }
        guard let index = AudioDeviceMatcher.bestMatch(video: video, usbSerial: usbSerial, candidates: candidates) else { return nil }
        return devices[index]
    }

    func start(video: CaptureDeviceDescriptor, usbSerial: String?, volume: Float, meter: AudioLevelMeter) throws -> StartResult {
        guard let device = Self.findDevice(for: video, usbSerial: usbSerial) else { throw ServiceError.noAudioDevice }

        // created before beginConfiguration: a throw in between would leave the configuration unbalanced
        var newInput: AVCaptureDeviceInput?
        if input?.device.uniqueID != device.uniqueID {
            newInput = try AVCaptureDeviceInput(device: device)
        }

        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }

            if let newInput {
                if let input { session.removeInput(input) }
                input = nil
                guard session.canAddInput(newInput) else { throw ServiceError.cannotAttach }
                session.addInput(newInput)
                input = newInput
            }
            if !session.outputs.contains(preview), session.canAddOutput(preview) {
                session.addOutput(preview)
            }
            if !session.outputs.contains(dataOutput), session.canAddOutput(dataOutput) {
                session.addOutput(dataOutput)
            }
            // nil = system default output, so it follows whatever the user picks in control center
            preview.outputDeviceUniqueID = nil
            preview.volume = volume
            // one known layout for the meter: interleaved native endian float32 pcm
            dataOutput.audioSettings = [
                AVFormatIDKey: NSNumber(value: kAudioFormatLinearPCM),
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let receiver = AudioLevelReceiver(meter: meter)
            dataOutput.setSampleBufferDelegate(receiver, queue: meterQueue)
            self.receiver = receiver
        }

        if !session.isRunning {
            session.startRunning()
        }
        let previewConnected = session.outputs.contains(preview)
            && preview.connections.contains { $0.isEnabled && $0.isActive }
        return StartResult(deviceID: device.uniqueID,
                           name: device.localizedName,
                           monitoring: previewConnected && session.isRunning)
    }

    func setVolume(_ volume: Float) {
        preview.volume = volume
    }

    func stop() {
        if session.isRunning {
            session.stopRunning()
        }
        dataOutput.setSampleBufferDelegate(nil, queue: nil)
        receiver = nil
        session.beginConfiguration()
        if let input { session.removeInput(input) }
        input = nil
        session.commitConfiguration()
    }
}

// MARK: - observable engine

@MainActor
@Observable
final class AudioPassthroughEngine {
    enum Status: Equatable {
        case idle
        case permissionDenied
        case noDevice
        case running
        case failed(String)
    }

    // what the audio follows: the capture device the video session is actually using
    struct Target: Equatable {
        var video: CaptureDeviceDescriptor
        var usbSerial: String?
    }

    private(set) var status: Status = .idle
    private(set) var deviceName: String?
    // display levels, 0..1 on a -60 dbfs .. 0 dbfs scale, smoothed for the hud bars
    private(set) var levels = AudioLevels.silent

    var volume: Double {
        didSet {
            guard volume != oldValue else { return }
            applyVolume()
        }
    }

    var isMuted: Bool {
        didSet {
            guard isMuted != oldValue else { return }
            applyVolume()
        }
    }

    // hud hidden == nobody's looking at the bars, skip the 30 hz observation churn
    @ObservationIgnored var meteringEnabled = true {
        didSet {
            guard meteringEnabled != oldValue, !meteringEnabled else { return }
            levels = .silent
        }
    }

    @ObservationIgnored private let service = AudioCaptureService()
    @ObservationIgnored private let meter = AudioLevelMeter()
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var activeAudioDeviceID: String?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var desiredRunning = false

    init(volume: Double, isMuted: Bool) {
        self.volume = volume
        self.isMuted = isMuted
    }

    private var effectiveVolume: Float {
        isMuted ? 0 : Float(min(max(volume, 0), 1))
    }

    func start() {
        guard !desiredRunning else { return }
        desiredRunning = true
        installObservers()
        startMetering()
        reconcile()
    }

    // follow a new capture device (nil == none / gone). only the serial showing up later for the same,
    // already unambiguous device doesn't bounce a running session
    func select(video: CaptureDeviceDescriptor?, usbSerial: String?) {
        let newTarget = video.map { Target(video: $0, usbSerial: usbSerial) }
        guard newTarget != target else { return }
        let onlySerialChanged = newTarget?.video == target?.video && status == .running
        target = newTarget
        if !onlySerialChanged {
            reconcile()
        }
    }

    func restart() {
        reconcile()
    }

    func stop() async {
        invalidate()
        await service.stop()
        finishStop()
    }

    func stopNonBlocking() {
        invalidate()
        let service = service
        Task.detached { await service.stop() }
        finishStop()
    }

    private func invalidate() {
        desiredRunning = false
        generation += 1
        sessionTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        meterTask?.cancel()
        meterTask = nil
    }

    private func finishStop() {
        status = .idle
        activeAudioDeviceID = nil
        meter.reset()
        levels = .silent
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && desiredRunning
    }

    private func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.desiredRunning, self.target != nil, self.status != .running else { return }
                // the card's audio interface often enumerates a beat after its video
                self.reconcile()
            }
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] notification in
            let uniqueID = (notification.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated {
                guard let self, self.desiredRunning, let uniqueID, uniqueID == self.activeAudioDeviceID else { return }
                self.reconcile()
            }
        })
        Task { [weak self, service] in
            await service.setEventHandler { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
        }
    }

    private func handle(_ event: AudioServiceEvent) {
        guard desiredRunning else { return }
        switch event {
        case .runtimeError(let message):
            status = .failed(message)
            let generation = generation
            retryTask?.cancel()
            retryTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, self.isCurrent(generation) else { return }
                self.reconcile()
            }
        }
    }

    // every change funnels thru here. each run waits for the previous one, so a stop can never overtake
    // the start it was meant to undo
    private func reconcile() {
        guard desiredRunning else { return }
        generation += 1
        let generation = generation
        retryTask?.cancel()
        retryTask = nil
        let previous = sessionTask
        previous?.cancel()
        let target = target
        sessionTask = Task {
            _ = await previous?.value
            guard self.isCurrent(generation) else { return }
            await self.run(generation: generation, target: target)
        }
    }

    private func run(generation: Int, target: Target?) async {
        guard let target else {
            // no capture device (or it went away): nothing of ours to monitor, so nothing on the speakers
            await service.stop()
            guard isCurrent(generation) else { return }
            activeAudioDeviceID = nil
            deviceName = nil
            meter.reset()
            levels = .silent
            status = .noDevice
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard isCurrent(generation) else { return }
            guard granted else {
                status = .permissionDenied
                return
            }
        default:
            status = .permissionDenied
            return
        }
        do {
            let result = try await service.start(video: target.video, usbSerial: target.usbSerial, volume: effectiveVolume, meter: meter)
            guard isCurrent(generation) else {
                if !desiredRunning { await service.stop() }
                return
            }
            activeAudioDeviceID = result.deviceID
            deviceName = result.name
            status = result.monitoring ? .running : .failed("audio monitor output didn't start")
        } catch {
            // whatever was running belonged to the previous device, it has to go either way
            await service.stop()
            guard isCurrent(generation) else { return }
            activeAudioDeviceID = nil
            meter.reset()
            levels = .silent
            if case AudioCaptureService.ServiceError.noAudioDevice = error {
                status = .noDevice
                deviceName = nil
            } else {
                status = .failed(error.localizedDescription)
            }
        }
    }

    private func applyVolume() {
        let value = effectiveVolume
        Task { [service] in await service.setVolume(value) }
    }

    // ~30 hz pull from the lock protected meter, w/ fast attack + slow release so the bars feel physical
    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self else { return }
                self.tickMeter()
            }
        }
    }

    private func tickMeter() {
        guard meteringEnabled else { return }
        let raw = meter.consume()
        func display(_ linear: Float) -> Float {
            guard linear > 0.000_001 else { return 0 }
            let db = 20 * log10(linear)
            return min(max((db + 60) / 60, 0), 1)
        }
        func smooth(_ old: Float, _ new: Float) -> Float {
            let value = new > old ? new : old * 0.82 + new * 0.18
            // snap the tail of the release to a real 0 instead of creeping forever
            return value < 0.003 ? 0 : value
        }
        let next = AudioLevels(leftRMS: smooth(levels.leftRMS, display(raw.leftRMS)),
                               rightRMS: smooth(levels.rightRMS, display(raw.rightRMS)),
                               leftPeak: smooth(levels.leftPeak, display(raw.leftPeak)),
                               rightPeak: smooth(levels.rightPeak, display(raw.rightPeak)))
        if next != levels && (abs(next.leftRMS - levels.leftRMS) > 0.002 || abs(next.rightRMS - levels.rightRMS) > 0.002
            || abs(next.leftPeak - levels.leftPeak) > 0.002 || abs(next.rightPeak - levels.rightPeak) > 0.002
            || next == .silent) {
            levels = next
        }
    }
}
