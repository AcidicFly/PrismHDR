import AppKit
import CoreMedia
import CoreVideo
import ImageIO
import Metal
import os
import PrismHDRCore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// the gpu side of prismhdr. one actor owns every metal object + the CAMetalLayer and runs on its own serial
// dispatch queue. capture and presentation are decoupled: the capture callback only drops the newest frame
// into a one slot mailbox and returns, and a CAMetalDisplayLink on its own thread drives presentation. it
// grabs the drawable first and only *then* pulls the newest frame, so the picture on screen is always the
// freshest one available at vsync instead of whichever frame happened to win a drawable

// MARK: - frame handoff

// unchecked bc CVPixelBuffer isn't annotated Sendable, but once avfoundation hands it over it's an
// immutable refcounted iosurface handle: we only ever read it thru metal textures, never write
struct CapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let presentationTime: CMTime
    let arrivalHostTime: CFTimeInterval
}

// same story for the layer: CAMetalLayer's drawable vending + property sets are thread safe (it's
// literally built to be driven from a render thread), the main thread only parents it in the view
struct MetalLayerReference: @unchecked Sendable {
    let layer: CAMetalLayer
}

// the display link's per vsync payload, handed from the link thread to the render queue
struct DisplayLinkUpdate: @unchecked Sendable {
    let drawable: CAMetalDrawable
    let targetPresentationTimestamp: CFTimeInterval
}

// keeps CVMetalTextures (and thus their iosurfaces) alive until the gpu is done reading them
private final class TextureKeepAlive: @unchecked Sendable {
    let textures: [CVMetalTexture]

    init(_ textures: [CVMetalTexture]) {
        self.textures = textures
    }
}

// one slot, newest wins. store + take are a couple of pointer swaps under an unfair lock, so the capture
// callback never waits on the gpu, the display or the render queue
final class FrameMailbox: Sendable {
    enum StoreResult: Equatable {
        case stored
        // an older frame was still waiting and never reached the screen
        case superseded
        // frozen: the frame on screen stays put
        case ignored
    }

    private struct State: Sendable {
        var frame: CapturedFrame?
        var frozen = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func store(_ frame: CapturedFrame) -> StoreResult {
        state.withLock { current in
            guard !current.frozen else { return .ignored }
            let replaced = current.frame != nil
            current.frame = frame
            return replaced ? .superseded : .stored
        }
    }

    func take() -> CapturedFrame? {
        state.withLock { current in
            let frame = current.frame
            current.frame = nil
            return frame
        }
    }

    func setFrozen(_ frozen: Bool) {
        state.withLock {
            $0.frozen = frozen
            if frozen { $0.frame = nil }
        }
    }

    func clear() {
        state.withLock { $0.frame = nil }
    }

    var hasPendingFrame: Bool { state.withLock { $0.frame != nil } }
}

// MARK: - stats

final class PipelineStats: Sendable {
    struct Snapshot: Sendable, Equatable {
        var capturedFrames = 0
        // command buffers the gpu finished
        var renderedFrames = 0
        // frames that actually reached the glass (presented handler w/ a real timestamp)
        var presentedFrames = 0
        // avfoundation dropped it before we ever saw it
        var droppedFrames = 0
        // replaced in the mailbox by a newer frame before the display link got to it
        var supersededFrames = 0
        // a vsync we had to skip (gpu still busy) or a drawable the compositor threw away
        var skippedFrames = 0
        var lastGPUMilliseconds = 0.0
        var smoothedGPUMilliseconds = 0.0
        // capture callback -> photons (presentedTime), the real end to end number
        var lastLatencyMilliseconds = 0.0
        var smoothedLatencyMilliseconds = 0.0

        // the honest split the hud shows: card / driver drops vs our own renderer skips
        var counters: PipelineCounters {
            PipelineCounters(capturedFrames: capturedFrames, presentedFrames: presentedFrames, captureDrops: droppedFrames,
                             supersededFrames: supersededFrames, skippedPresents: skippedFrames)
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    func frameCaptured() {
        state.withLock { $0.capturedFrames += 1 }
    }

    func frameDropped() {
        state.withLock { $0.droppedFrames += 1 }
    }

    func frameSuperseded() {
        state.withLock { $0.supersededFrames += 1 }
    }

    func frameSkipped() {
        state.withLock { $0.skippedFrames += 1 }
    }

    func gpuCompleted(milliseconds: Double) {
        state.withLock {
            $0.renderedFrames += 1
            $0.lastGPUMilliseconds = milliseconds
            $0.smoothedGPUMilliseconds = $0.smoothedGPUMilliseconds == 0
                ? milliseconds
                : $0.smoothedGPUMilliseconds * 0.9 + milliseconds * 0.1
        }
    }

    func framePresented(latencyMilliseconds: Double) {
        state.withLock {
            $0.presentedFrames += 1
            $0.lastLatencyMilliseconds = latencyMilliseconds
            $0.smoothedLatencyMilliseconds = $0.smoothedLatencyMilliseconds == 0
                ? latencyMilliseconds
                : $0.smoothedLatencyMilliseconds * 0.9 + latencyMilliseconds * 0.1
        }
    }

    func reset() {
        state.withLock { $0 = Snapshot() }
    }

    func snapshot() -> Snapshot {
        state.withLock { $0 }
    }
}

// MARK: - configuration

struct RenderConfiguration: Sendable, Equatable {
    var settings = RenderSettings()
    // nil = no hardware hint, fall back to the pixel buffer's own colour attachments
    var transferHint: ContentTransfer?
    var headroom: Double = 1
    var hdrMetadata: HDMIHDRMetadata?
    var frozen = false

    var targetPeakNits: Double {
        EDR.targetPeakNits(headroom: headroom, paperWhiteNits: settings.paperWhiteNits)
    }

    // the peak the roll-off assumes for *this* transfer: pq metadata, hlg's display peak, or sdr white
    // (+ boost). never the 4000 nit pq guess for sdr / hlg, that's what squashed sdr white before
    func effectiveSourcePeakNits(for transfer: ContentTransfer) -> Double {
        EDR.effectiveSourcePeakNits(transfer: transfer,
                                    maxCLL: hdrMetadata?.maxCLL,
                                    masteringMax: hdrMetadata?.maxMasteringLuminance,
                                    paperWhiteNits: settings.paperWhiteNits,
                                    targetPeakNits: targetPeakNits,
                                    sdrHighlightBoost: settings.sdrHighlightBoost)
    }
}

// what the renderer actually decided for the current frame, surfaced in the diagnostics panel
struct ResolvedSourceInfo: Sendable, Equatable {
    var pixelFormat: UInt32 = 0
    var width = 0
    var height = 0
    var transfer: ContentTransfer = .sdr
    var matrix: YCbCrMatrix = .bt709
    var range: QuantizationRange = .limited
    var bitDepth = 8
    var chroma: ChromaSubsampling = .yuv420
    var shaderSource = ""
}

// MARK: - source formats

struct SourceDescriptor {
    let layout: SourceLayout
    let plane0: MTLPixelFormat
    let plane1: MTLPixelFormat?
    let bitDepth: Int
    let containerBits: Int
    let chroma: ChromaSubsampling
    let defaultRange: QuantizationRange

    var isYCbCr: Bool { layout != .rgb }

    static func make(for pixelFormat: OSType) -> SourceDescriptor? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            SourceDescriptor(layout: .biplanar, plane0: .r8Unorm, plane1: .rg8Unorm, bitDepth: 8, containerBits: 8, chroma: .yuv420, defaultRange: .limited)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            SourceDescriptor(layout: .biplanar, plane0: .r8Unorm, plane1: .rg8Unorm, bitDepth: 8, containerBits: 8, chroma: .yuv420, defaultRange: .full)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv420, defaultRange: .limited)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv420, defaultRange: .full)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv422, defaultRange: .limited)
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv422, defaultRange: .full)
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv444, defaultRange: .limited)
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            SourceDescriptor(layout: .biplanar, plane0: .r16Unorm, plane1: .rg16Unorm, bitDepth: 10, containerBits: 16, chroma: .yuv444, defaultRange: .full)
        case kCVPixelFormatType_422YpCbCr8_yuvs:
            // Y0 Cb Y1 Cr, read as plain rgba8 at half width + unpacked in the shader (no hw chroma filter)
            SourceDescriptor(layout: .packedYUVS, plane0: .rgba8Unorm, plane1: nil, bitDepth: 8, containerBits: 8, chroma: .yuv422, defaultRange: .limited)
        case kCVPixelFormatType_422YpCbCr8:
            // '2vuy' Cb Y0 Cr Y1, same deal w/ the other byte order
            SourceDescriptor(layout: .packed2VUY, plane0: .rgba8Unorm, plane1: nil, bitDepth: 8, containerBits: 8, chroma: .yuv422, defaultRange: .limited)
        case kCVPixelFormatType_32BGRA:
            SourceDescriptor(layout: .rgb, plane0: .bgra8Unorm, plane1: nil, bitDepth: 8, containerBits: 8, chroma: .rgb, defaultRange: .full)
        default:
            nil
        }
    }
}

// MARK: - snapshot payload

struct SnapshotImage: Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixels: Data
    let format: SnapshotFormat
    let transfer: ContentTransfer
}

// MARK: - shader loading

enum ShaderLibraryLoader {
    static let requiredFunctions = ["debandSummarize", "debandSummarizeCoarse", "decodeToIntermediate", "fullscreenVertex", "presentFragment"]

    struct LoadError: Error, CustomStringConvertible {
        let description: String
    }

    // 1. precompiled default.metallib in the .app (build-app.sh)
    // 2. xcode's default library
    // 3. compile HDRShaders.metal at runtime (app resources, swiftpm resource bundle, or the source tree)
    static func makeLibrary(device: MTLDevice) throws -> (MTLLibrary, String) {
        if let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
           let library = try? device.makeLibrary(URL: url), hasAllFunctions(library) {
            return (library, "default.metallib")
        }
        if let library = device.makeDefaultLibrary(), hasAllFunctions(library) {
            return (library, "default library")
        }
        var lastError: Error?
        for url in sourceCandidates() {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            do {
                let options = MTLCompileOptions()
                options.mathMode = .fast
                let library = try device.makeLibrary(source: source, options: options)
                if hasAllFunctions(library) {
                    return (library, "runtime compiled \(url.lastPathComponent)")
                }
            } catch {
                lastError = error
            }
        }
        throw LoadError(description: "couldn't load HDRShaders: \(lastError.map(String.init(describing:)) ?? "no metallib or .metal source found")")
    }

    private static func hasAllFunctions(_ library: MTLLibrary) -> Bool {
        let names = Set(library.functionNames)
        return requiredFunctions.allSatisfy(names.contains)
    }

    static func sourceCandidates() -> [URL] {
        var urls: [URL] = []
        if let url = Bundle.main.url(forResource: "HDRShaders", withExtension: "metal") {
            urls.append(url)
        }
        // swiftpm drops a resource bundle next to the executable for `swift run`. looked up by hand on
        // purpose: Bundle.module fatalErrors when it can't find the bundle, which is a terrible way to die
        let bundleName = "PrismHDR_PrismHDR.bundle"
        let roots = [Bundle.main.resourceURL, Bundle.main.bundleURL, Bundle.main.executableURL?.deletingLastPathComponent()]
        for root in roots.compactMap({ $0 }) {
            let bundleURL = root.appendingPathComponent(bundleName)
            if let bundle = Bundle(url: bundleURL), let url = bundle.url(forResource: "HDRShaders", withExtension: "metal") {
                urls.append(url)
            }
            urls.append(bundleURL.appendingPathComponent("HDRShaders.metal"))
            urls.append(bundleURL.appendingPathComponent("Contents/Resources/HDRShaders.metal"))
        }
        // last resort for dev builds: the source tree this binary was compiled from
        urls.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Shaders/HDRShaders.metal"))
        return urls
    }
}

// MARK: - display link thread

// CAMetalDisplayLink wants a run loop, and the render queue is a dispatch queue, so the link lives on its
// own thread. everything that touches the link happens on that thread (perform), and the thread never
// blocks on anyone else: perform is fire and forget, so render queue -> link thread can't deadlock with
// link thread -> render queue
final class DisplayLinkThread: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private let thread: Thread
    private let started = DispatchSemaphore(value: 0)
    // written once on the link thread before `started` signals, read-only afterwards
    private var runLoop: CFRunLoop?
    // link thread only
    private var link: CAMetalDisplayLink?
    private var handler: (@Sendable (DisplayLinkUpdate) -> Void)?
    // link thread only, re-applied to every new link
    private var pacing: DisplayPacing.FrameRateRange?

    init(name: String) {
        let box = ThreadEntry()
        thread = Thread { box.body?() }
        super.init()
        box.body = { [unowned self] in self.threadMain() }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
        // the thread only has to reach its run loop, nothing it does can wait on us
        started.wait()
    }

    private final class ThreadEntry: @unchecked Sendable {
        var body: (() -> Void)?
    }

    private func threadMain() {
        runLoop = CFRunLoopGetCurrent()
        // a port keeps the run loop alive while no link is attached
        RunLoop.current.add(NSMachPort(), forMode: .default)
        started.signal()
        while true {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
    }

    func perform(_ block: @escaping @Sendable () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    func setHandler(_ handler: @escaping @Sendable (DisplayLinkUpdate) -> Void) {
        perform { [self] in self.handler = handler }
    }

    func attach(_ reference: MetalLayerReference) {
        perform { [self] in
            self.link?.invalidate()
            let link = CAMetalDisplayLink(metalLayer: reference.layer)
            // render for the very next vsync, no extra frame of queueing
            link.preferredFrameLatency = 1
            if let pacing = self.pacing {
                link.preferredFrameRateRange = Self.frameRateRange(pacing)
            }
            link.delegate = self
            link.add(to: .current, forMode: .default)
            self.link = link
        }
    }

    // vrr pacing: tick at the capture rate (or a clean multiple) so a 48-144 hz panel locks onto the source
    // instead of 2-3 pulling it down onto a fixed cadence
    func setPacing(_ range: DisplayPacing.FrameRateRange) {
        perform { [self] in
            guard self.pacing != range else { return }
            self.pacing = range
            self.link?.preferredFrameRateRange = Self.frameRateRange(range)
        }
    }

    private static func frameRateRange(_ range: DisplayPacing.FrameRateRange) -> CAFrameRateRange {
        CAFrameRateRange(minimum: Float(range.minimum), maximum: Float(range.maximum), preferred: Float(range.preferred))
    }

    func detach() {
        perform { [self] in
            self.link?.invalidate()
            self.link = nil
        }
    }

    // drawableSize changes go thru the link thread so they never race the link's own drawable vending
    func setDrawableSize(_ size: CGSize, on reference: MetalLayerReference) {
        perform {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            reference.layer.drawableSize = size
            CATransaction.commit()
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        handler?(DisplayLinkUpdate(drawable: update.drawable, targetPresentationTimestamp: update.targetPresentationTimestamp))
    }
}

// MARK: - renderer

actor HDRRenderer {
    enum RendererError: Error, CustomStringConvertible {
        case noDevice
        case setup(String)

        var description: String {
            switch self {
            case .noDevice: "no metal device"
            case .setup(let reason): reason
            }
        }
    }

    nonisolated let renderQueue: DispatchSerialQueue
    nonisolated let device: MTLDevice
    nonisolated let stats = PipelineStats()
    nonisolated let shaderOrigin: String
    nonisolated let mailbox = FrameMailbox()
    // the standby <-> live liquid portal sweep (StageCoordinator pushes it synchronously from the main
    // actor), sampled every vsync at the display link's target presentation time
    nonisolated let portalTrackLock = OSAllocatedUnfairLock(initialState: LiquidPortalTrack.settledStandby)

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        renderQueue.asUnownedSerialExecutor()
    }

    private let commandQueue: MTLCommandQueue
    private let decodePipeline: MTLComputePipelineState
    private let summarizePipeline: MTLComputePipelineState
    private let summarizeCoarsePipeline: MTLComputePipelineState
    private let presentPipelineFloat: MTLRenderPipelineState
    private let presentPipelineUnorm16: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let displayLink: DisplayLinkThread
    // never blocks: a vsync that finds the gpu 2 frames behind is skipped instead of stalling the link
    private let inFlight = DispatchSemaphore(value: 2)
    private let sessionSeed = UInt32.random(in: 1...UInt32.max)

    private var layer: CAMetalLayer?
    private var configuration = RenderConfiguration()
    // the frame on screen, re-rendered when settings / size change (and kept while frozen)
    private var currentFrame: CapturedFrame?
    // arrival time of a frame fresh from the mailbox that hasn't been presented yet (latency sample)
    private var pendingArrival: CFTimeInterval?
    private var needsRedraw = true
    private var intermediate: MTLTexture?
    // the intermediate holds currentFrame's live decode (w/ the current configuration), so a redraw w/o a
    // new frame (the portal sweeping over a frozen / slow source, a resize) only has to re-present it
    private var intermediateValid = false
    // what the intermediate was decoded from, for re-presenting it w/o touching the pixel buffer again
    private var decodedSource: DecodedSource?
    // the last presented frame had the portal on it: one more clean frame once it comes to rest
    private var wasPortalActive = false
    // deband summary pyramid (1/8 + 1/32 of the source), private + reused until the source size changes
    private var debandLevel8: MTLTexture?
    private var debandLevel32: MTLTexture?
    // bound in the deband slots while deband is off, so the decode kernel never sees an empty binding
    private let emptyDebandLevel: MTLTexture
    // only ever counts up: drives the deband offsets + grain / dither so they never sit still
    private var frameIndex: UInt32 = 0
    private var appliedLayerState: LayerState?
    private var resolved = ResolvedSourceInfo()

    private struct DecodedSource {
        let width: Int
        let height: Int
        let transfer: ContentTransfer
        let primaries2020: Bool
    }

    private struct LayerState: Equatable {
        var nativePQ: Bool
        var metadata: HDMIHDRMetadata?
        var paperWhiteNits: Double
        // effective source peak of the current transfer, for the CAEDRMetadata fallback
        var fallbackPeakNits: Double
    }

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        guard let commandQueue = device.makeCommandQueue() else { throw RendererError.setup("no command queue") }
        self.device = device
        self.commandQueue = commandQueue
        self.renderQueue = DispatchSerialQueue(label: "com.prismhdr.render", qos: .userInteractive)

        let library: MTLLibrary
        do {
            (library, shaderOrigin) = try ShaderLibraryLoader.makeLibrary(device: device)
        } catch {
            throw RendererError.setup(String(describing: error))
        }

        guard let decode = library.makeFunction(name: "decodeToIntermediate"),
              let summarize = library.makeFunction(name: "debandSummarize"),
              let summarizeCoarse = library.makeFunction(name: "debandSummarizeCoarse"),
              let vertex = library.makeFunction(name: "fullscreenVertex"),
              let fragment = library.makeFunction(name: "presentFragment") else {
            throw RendererError.setup("shader functions missing")
        }
        do {
            decodePipeline = try device.makeComputePipelineState(function: decode)
            summarizePipeline = try device.makeComputePipelineState(function: summarize)
            summarizeCoarsePipeline = try device.makeComputePipelineState(function: summarizeCoarse)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "prismhdr.present"
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .rgba16Float
            presentPipelineFloat = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.colorAttachments[0].pixelFormat = .rgba16Unorm
            presentPipelineUnorm16 = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw RendererError.setup("pipeline: \(error)")
        }

        let emptyDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
        emptyDescriptor.usage = [.shaderRead]
        emptyDescriptor.storageMode = .private
        guard let empty = device.makeTexture(descriptor: emptyDescriptor) else { throw RendererError.setup("deband placeholder") }
        empty.label = "prismhdr.deband.placeholder"
        emptyDebandLevel = empty

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw RendererError.setup("texture cache")
        }
        textureCache = cache
        displayLink = DisplayLinkThread(name: "com.prismhdr.display-link")
        resolved.shaderSource = shaderOrigin

        // last on purpose: self escapes into the link thread's handler here. the link thread hops onto the
        // render queue synchronously, it never waits on anything that could be waiting on it
        displayLink.setHandler { [weak self] update in
            guard let self else { return }
            self.renderQueue.sync {
                self.assumeIsolated { renderer in renderer.presentTick(update) }
            }
        }
    }

    // fifo hop onto the render queue (Task { await } doesn't promise ordering, this does)
    nonisolated func enqueue(_ work: @escaping @Sendable (isolated HDRRenderer) -> Void) {
        renderQueue.async {
            self.assumeIsolated { renderer in work(renderer) }
        }
    }

    // MARK: layer

    func attach(_ reference: MetalLayerReference) {
        let layer = reference.layer
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.wantsExtendedDynamicRangeContent = true
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.displaySyncEnabled = true
        layer.isOpaque = true
        self.layer = layer
        appliedLayerState = nil
        applyLayerState(transfer: resolved.transfer)
        needsRedraw = true
        displayLink.attach(reference)
    }

    // only detaches the layer it was handed: a late dismantle of an old view can't kill a newer one
    func detachLayer(_ reference: MetalLayerReference) {
        guard let layer, layer === reference.layer else { return }
        displayLink.detach()
        self.layer = nil
        appliedLayerState = nil
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func setDrawableSize(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1, let layer else { return }
        displayLink.setDrawableSize(size, on: MetalLayerReference(layer: layer))
        needsRedraw = true
    }

    func update(configuration newValue: RenderConfiguration) {
        guard newValue != configuration else { return }
        if newValue.frozen != configuration.frozen {
            mailbox.setFrozen(newValue.frozen)
        }
        configuration = newValue
        applyLayerState(transfer: resolved.transfer)
        // any setting may change the decode (matrix, range, deband, transfer hint ...)
        intermediateValid = false
        needsRedraw = true
    }

    func currentResolvedInfo() -> ResolvedSourceInfo { resolved }

    func setPacing(_ range: DisplayPacing.FrameRateRange) {
        displayLink.setPacing(range)
    }

    // never hops: the next vsync on the render queue simply samples the new track
    nonisolated func setPortalTrack(_ track: LiquidPortalTrack) {
        portalTrackLock.withLock { $0 = track }
    }

    // MARK: frames

    // the capture callback's whole job: park the newest frame + return. no render queue hop, no gpu work,
    // never blocks on a drawable
    nonisolated func ingest(_ frame: CapturedFrame) {
        stats.frameCaptured()
        if mailbox.store(frame) == .superseded {
            stats.frameSuperseded()
        }
    }

    func clearFrame() {
        mailbox.clear()
        currentFrame = nil
        pendingArrival = nil
        intermediate = nil
        intermediateValid = false
        decodedSource = nil
        debandLevel8 = nil
        debandLevel32 = nil
        needsRedraw = true
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func redraw() {
        needsRedraw = true
    }

    var hasFrame: Bool { currentFrame != nil || mailbox.hasPendingFrame }

    // MARK: layer colour state

    private func applyLayerState(transfer: ContentTransfer) {
        guard let layer else { return }
        let settings = configuration.settings
        let nativePQ = settings.outputPipeline == .nativePQ
        let state = LayerState(nativePQ: nativePQ,
                               metadata: nativePQ ? configuration.hdrMetadata : nil,
                               paperWhiteNits: settings.paperWhiteNits,
                               fallbackPeakNits: nativePQ ? configuration.effectiveSourcePeakNits(for: transfer) : 0)
        guard state != appliedLayerState else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if nativePQ {
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            // the live drm infoframe becomes real hdr10 static metadata, so the compositor tone maps
            // exactly like a tv would for this source. 1.0 linear == paper white, same as the edr path
            let scale = Float(state.paperWhiteNits)
            if let metadata = configuration.hdrMetadata, let display = metadata.masteringDisplayColorVolumeSEI {
                layer.edrMetadata = CAEDRMetadata.hdr10(displayInfo: display, contentInfo: metadata.contentLightLevelSEI, opticalOutputScale: scale)
            } else {
                // no metadata: the same per transfer effective peak the edr roll-off uses
                layer.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: Float(state.fallbackPeakNits), opticalOutputScale: scale)
            }
        } else {
            // we do our own bt.2390 roll-off into the headroom, so no system tone mapping on top
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
            layer.edrMetadata = nil
        }
        CATransaction.commit()
        appliedLayerState = state
    }

    // MARK: rendering

    private struct PreparedSource {
        let descriptor: SourceDescriptor
        let plane0: MTLTexture
        let plane1: MTLTexture?
        let cvTextures: [CVMetalTexture]
        let width: Int
        let height: Int
        let decode: DecodeUniforms
        let transfer: ContentTransfer
        let primaries2020: Bool
    }

    // one vsync. the link already handed us a drawable, so pull whatever frame is newest *right now*
    fileprivate func presentTick(_ update: DisplayLinkUpdate) {
        guard let layer, update.drawable.layer === layer else { return }
        var freshFrame = false
        if let frame = mailbox.take() {
            currentFrame = frame
            pendingArrival = frame.arrivalHostTime
            needsRedraw = true
            freshFrame = true
            intermediateValid = false
        }
        // the liquid portal on the swiftui side's reference clock: host time + the track's offset. every vsync
        // of a sweep renders (connect + the frozen frame disconnect alike), plus one clean frame at rest
        let track = portalTrackLock.withLock { $0 }
        let portalSample = track.sample(atRefTime: update.targetPresentationTimestamp + track.clockOffset)
        if portalSample.isActive || wasPortalActive {
            needsRedraw = true
        }
        guard needsRedraw else { return }
        guard inFlight.wait(timeout: .now()) == .success else {
            // gpu still chewing on the last two, try again next vsync (newer frame by then anyway)
            stats.frameSkipped()
            return
        }
        var handedToGPU = false
        defer {
            if !handedToGPU { inFlight.signal() }
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        commandBuffer.label = "prismhdr.frame"
        frameIndex &+= 1

        let drawable = update.drawable
        let target = drawable.texture
        let output: PresentOutput = configuration.settings.outputPipeline == .nativePQ ? .nativePQ : .linearEDR
        // the exact drawable px per window pt (sub pixel lock w/ the swiftui darkroom), the screen's backing
        // scale until the window has been measured
        let backingScale = track.windowWidth > 1 ? Double(target.width) / track.windowWidth : track.backingScale
        // the cv textures this frame samples, owned by the completed handler until the gpu is done
        let keepAlive: TextureKeepAlive?
        if !freshFrame, intermediateValid, currentFrame != nil, let intermediate, let decoded = decodedSource {
            // no new frame (portal sweeping over a frozen or slower source, a resize): the intermediate is
            // already this frame's decode, only re-present it
            applyLayerState(transfer: decoded.transfer)
            let viewport = letterbox(source: CGSize(width: decoded.width, height: decoded.height),
                                     into: CGSize(width: target.width, height: target.height))
            var uniforms = makePresentUniforms(decoded, viewport: viewport, output: output)
            uniforms.setPortal(portalSample, track: track, backingScale: backingScale)
            guard encodePresent(intermediate: intermediate, into: target, viewport: viewport, uniforms: uniforms,
                                pipeline: presentPipelineFloat, clear: true, commandBuffer: commandBuffer) else { return }
            keepAlive = nil
        } else if let frame = currentFrame,
                  let source = prepareSource(frame.pixelBuffer, snapshot: false),
                  let intermediate = ensureIntermediate(width: source.width, height: source.height) {
            applyLayerState(transfer: source.transfer)
            encodeDecode(source, into: intermediate, commandBuffer: commandBuffer)
            let decoded = DecodedSource(width: source.width, height: source.height, transfer: source.transfer,
                                        primaries2020: source.primaries2020)
            decodedSource = decoded
            intermediateValid = true
            let viewport = letterbox(source: CGSize(width: source.width, height: source.height),
                                     into: CGSize(width: target.width, height: target.height))
            var uniforms = makePresentUniforms(decoded, viewport: viewport, output: output)
            uniforms.setPortal(portalSample, track: track, backingScale: backingScale)
            guard encodePresent(intermediate: intermediate, into: target, viewport: viewport, uniforms: uniforms,
                                pipeline: presentPipelineFloat, clear: true, commandBuffer: commandBuffer) else { return }
            keepAlive = TextureKeepAlive(source.cvTextures)
        } else {
            encodeClear(target, commandBuffer: commandBuffer)
            keepAlive = nil
        }

        commandBuffer.addCompletedHandler { [stats, inFlight, keepAlive] buffer in
            withExtendedLifetime(keepAlive) {}
            stats.gpuCompleted(milliseconds: max(buffer.gpuEndTime - buffer.gpuStartTime, 0) * 1000)
            inFlight.signal()
        }
        if let arrival = pendingArrival {
            // real capture -> glass latency: presentedTime is when the frame actually hit the display
            drawable.addPresentedHandler { [stats] presented in
                let when = presented.presentedTime
                if when > 0 {
                    stats.framePresented(latencyMilliseconds: max(when - arrival, 0) * 1000)
                } else {
                    stats.frameSkipped()
                }
            }
            pendingArrival = nil
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        handedToGPU = true
        needsRedraw = false
        wasPortalActive = portalSample.isActive
        // the cache holds on to iosurface backed textures until it's flushed. the completed handler owns
        // the ones this frame still needs, everything else can go
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    private func encodeClear(_ target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
    }

    private func encodePresent(intermediate: MTLTexture,
                               into target: MTLTexture,
                               viewport: CGRect,
                               uniforms: PresentUniforms,
                               pipeline: MTLRenderPipelineState,
                               clear: Bool,
                               commandBuffer: MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = clear ? .clear : .dontCare
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var uniforms = uniforms
        encoder.label = "present"
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(MTLViewport(originX: viewport.minX, originY: viewport.minY, width: viewport.width, height: viewport.height, znear: 0, zfar: 1))
        encoder.setFragmentTexture(intermediate, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PresentUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    // one serial compute encoder: summary pyramid (only w/ deband on) -> decode. serial dispatch == each
    // pass sees the previous one's writes
    private func encodeDecode(_ source: PreparedSource, into output: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        var uniforms = source.decode
        let plane1 = source.plane1 ?? source.plane0
        var levels: (MTLTexture, MTLTexture)?
        if uniforms.isDebandEnabled, let pyramid = ensureDebandLevels(width: source.width, height: source.height) {
            levels = pyramid
            encoder.label = "deband summary + decode"
            encoder.setComputePipelineState(summarizePipeline)
            encoder.setTexture(source.plane0, index: 0)
            encoder.setTexture(plane1, index: 1)
            encoder.setTexture(pyramid.0, index: 2)
            encoder.setBytes(&uniforms, length: MemoryLayout<DecodeUniforms>.stride, index: 0)
            dispatch(encoder, summarizePipeline, width: pyramid.0.width, height: pyramid.0.height)

            encoder.setComputePipelineState(summarizeCoarsePipeline)
            encoder.setTexture(pyramid.0, index: 0)
            encoder.setTexture(pyramid.1, index: 1)
            dispatch(encoder, summarizeCoarsePipeline, width: pyramid.1.width, height: pyramid.1.height)
        } else {
            encoder.label = "decode"
            // no summary == the shader skips the deband entirely
            uniforms.deband = .zero
        }
        encoder.setComputePipelineState(decodePipeline)
        encoder.setTexture(source.plane0, index: 0)
        encoder.setTexture(plane1, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setTexture(levels?.0 ?? emptyDebandLevel, index: 3)
        encoder.setTexture(levels?.1 ?? emptyDebandLevel, index: 4)
        encoder.setBytes(&uniforms, length: MemoryLayout<DecodeUniforms>.stride, index: 0)
        dispatch(encoder, decodePipeline, width: source.width, height: source.height)
        encoder.endEncoding()
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(pipeline.maxTotalThreadsPerThreadgroup / threadWidth, 1)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: threadWidth, height: min(threadHeight, 16), depth: 1))
    }

    // compact float32 summary levels (exact sub code means, ~2 MB at 4k), only reallocated on a size change
    private func ensureDebandLevels(width: Int, height: Int) -> (MTLTexture, MTLTexture)? {
        let fine = DecodeUniforms.debandLevelSize(width: width, height: height, block: DecodeUniforms.debandBlock)
        let coarse = DecodeUniforms.debandLevelSize(width: fine.width, height: fine.height,
                                                    block: DecodeUniforms.debandCoarseBlock / DecodeUniforms.debandBlock)
        if let level8 = debandLevel8, let level32 = debandLevel32,
           level8.width == fine.width, level8.height == fine.height,
           level32.width == coarse.width, level32.height == coarse.height {
            return (level8, level32)
        }
        func make(_ size: (width: Int, height: Int), label: String) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: size.width, height: size.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            let texture = device.makeTexture(descriptor: descriptor)
            texture?.label = label
            return texture
        }
        guard let level8 = make(fine, label: "prismhdr.deband.1/8"), let level32 = make(coarse, label: "prismhdr.deband.1/32") else {
            debandLevel8 = nil
            debandLevel32 = nil
            return nil
        }
        debandLevel8 = level8
        debandLevel32 = level32
        return (level8, level32)
    }

    private func ensureIntermediate(width: Int, height: Int) -> MTLTexture? {
        if let intermediate, intermediate.width == width, intermediate.height == height {
            return intermediate
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        texture?.label = "prismhdr.intermediate"
        intermediate = texture
        return texture
    }

    private func makeTexture(_ pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, layout: SourceLayout) -> (MTLTexture, CVMetalTexture)? {
        let planar = CVPixelBufferIsPlanar(pixelBuffer)
        var width = planar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) : CVPixelBufferGetWidth(pixelBuffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) : CVPixelBufferGetHeight(pixelBuffer)
        if layout.isPacked422 {
            // one rgba8 texel per 2 pixel pair
            width = SourceLayout.packedTextureWidth(lumaWidth: width, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
        }
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, format, width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (texture, cvTexture)
    }

    private func prepareSource(_ pixelBuffer: CVPixelBuffer, snapshot: Bool) -> PreparedSource? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard let descriptor = SourceDescriptor.make(for: pixelFormat) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        guard let (plane0, cv0) = makeTexture(pixelBuffer, plane: 0, format: descriptor.plane0, layout: descriptor.layout) else { return nil }
        var cvTextures = [cv0]
        var plane1: MTLTexture?
        if let format1 = descriptor.plane1 {
            guard let (texture, cv1) = makeTexture(pixelBuffer, plane: 1, format: format1, layout: descriptor.layout) else { return nil }
            plane1 = texture
            cvTextures.append(cv1)
        }

        let attachments = ColorAttachments(pixelBuffer)
        let settings = configuration.settings

        // transfer: forced mode / elgato hint first, then whatever the buffer itself claims
        let transfer = configuration.transferHint ?? attachments.transfer ?? .sdr
        let isHDR = transfer != .sdr

        let matrix: YCbCrMatrix
        switch settings.ycbcrMatrix {
        case .bt2020: matrix = .bt2020
        case .bt709: matrix = .bt709
        case .auto: matrix = isHDR ? .bt2020 : (attachments.matrix ?? .bt709)
        }

        let range: QuantizationRange
        switch settings.colorRange {
        case .limited: range = .limited
        case .full: range = .full
        case .auto: range = descriptor.defaultRange
        }

        let transform = descriptor.isYCbCr
            ? YCbCrDecodeTransform.make(matrix: matrix, range: range, bitDepth: descriptor.bitDepth, containerBits: descriptor.containerBits)
            : .identity

        // packed 4:2:2 handles its own (co-sited) chroma in the shader, only bi-planar needs the nudge
        let nudge = descriptor.layout == .biplanar ? chromaNudge(chroma: descriptor.chroma, location: attachments.chromaLocation) : .zero
        // snapshots are the clean signal: no deband, no grain
        let decode = DecodeUniforms.make(transform: transform,
                                         width: width,
                                         height: height,
                                         layout: descriptor.layout,
                                         chromaNudge: nudge,
                                         deband: snapshot ? .off : settings.debandStrength.parameters,
                                         bitDepth: descriptor.bitDepth,
                                         containerBits: descriptor.containerBits,
                                         range: range,
                                         frameIndex: frameIndex,
                                         seed: sessionSeed)

        let primaries2020 = isHDR || attachments.primaries2020
        if !snapshot {
            resolved = ResolvedSourceInfo(pixelFormat: pixelFormat, width: width, height: height, transfer: transfer,
                                          matrix: matrix, range: range, bitDepth: descriptor.bitDepth,
                                          chroma: descriptor.chroma, shaderSource: shaderOrigin)
        }
        return PreparedSource(descriptor: descriptor, plane0: plane0, plane1: plane1, cvTextures: cvTextures,
                              width: width, height: height, decode: decode, transfer: transfer, primaries2020: primaries2020)
    }

    // where the chroma samples really sit vs where bilinear sampling assumes (texel centre), in luma px
    private func chromaNudge(chroma: ChromaSubsampling, location: CFString?) -> SIMD2<Float> {
        let horizontal = chroma == .yuv420 || chroma == .yuv422
        let vertical = chroma == .yuv420
        var x: Float = horizontal ? 0.5 : 0 // default: mpeg-2 style left siting
        var y: Float = 0
        if let location {
            switch location {
            case kCVImageBufferChromaLocation_Center:
                x = 0
            case kCVImageBufferChromaLocation_TopLeft:
                x = horizontal ? 0.5 : 0
                y = vertical ? 0.5 : 0
            case kCVImageBufferChromaLocation_Top:
                x = 0
                y = vertical ? 0.5 : 0
            case kCVImageBufferChromaLocation_BottomLeft:
                x = horizontal ? 0.5 : 0
                y = vertical ? -0.5 : 0
            case kCVImageBufferChromaLocation_Bottom:
                x = 0
                y = vertical ? -0.5 : 0
            default:
                break
            }
        }
        return SIMD2(x, y)
    }

    private func makePresentUniforms(_ source: DecodedSource, viewport: CGRect, output: PresentOutput) -> PresentUniforms {
        PresentUniforms.make(sourceWidth: source.width,
                             sourceHeight: source.height,
                             viewportWidth: Double(viewport.width),
                             viewportHeight: Double(viewport.height),
                             transfer: source.transfer,
                             primaries2020: source.primaries2020,
                             output: output,
                             settings: configuration.settings,
                             targetPeakNits: configuration.targetPeakNits,
                             sourcePeakNits: configuration.effectiveSourcePeakNits(for: source.transfer),
                             frameIndex: frameIndex)
    }

    private func letterbox(source: CGSize, into target: CGSize) -> CGRect {
        guard source.width > 0, source.height > 0, target.width > 0, target.height > 0 else {
            return CGRect(origin: .zero, size: target)
        }
        let sourceAspect = source.width / source.height
        let targetAspect = target.width / target.height
        var size = target
        if targetAspect > sourceAspect {
            size.width = (target.height * sourceAspect).rounded()
        } else {
            size.height = (target.width / sourceAspect).rounded()
        }
        let origin = CGPoint(x: ((target.width - size.width) / 2).rounded(), y: ((target.height - size.height) / 2).rounded())
        return CGRect(origin: origin, size: size)
    }

    // MARK: snapshots

    // renders the current frame at source resolution w/ no display tone mapping, overlays, deband or grain,
    // so the file keeps the full mastered hdr range: pq bt.2020 16 bit png, or half float linear (1.0 = paper white)
    func makeSnapshot(format: SnapshotFormat) -> SnapshotImage? {
        guard let frame = currentFrame,
              let source = prepareSource(frame.pixelBuffer, snapshot: true),
              let intermediate = ensureIntermediate(width: source.width, height: source.height),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
        defer { CVMetalTextureCacheFlush(textureCache, 0) }

        let pixelFormat: MTLPixelFormat = format == .pqPNG16 ? .rgba16Unorm : .rgba16Float
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: source.width, height: source.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor) else { return nil }

        encodeDecode(source, into: intermediate, commandBuffer: commandBuffer)
        // the clean (deband / grain free) snapshot decode now sits in the shared intermediate
        intermediateValid = false
        let viewport = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let decoded = DecodedSource(width: source.width, height: source.height, transfer: source.transfer,
                                    primaries2020: source.primaries2020)
        let uniforms = makePresentUniforms(decoded, viewport: viewport, output: format == .pqPNG16 ? .snapshotPQ : .snapshotLinear)
        guard encodePresent(intermediate: intermediate, into: target, viewport: viewport, uniforms: uniforms,
                            pipeline: format == .pqPNG16 ? presentPipelineUnorm16 : presentPipelineFloat,
                            clear: false, commandBuffer: commandBuffer) else { return nil }
        commandBuffer.commit()
        // rare + user initiated, so blocking the render queue for a few ms is fine
        commandBuffer.waitUntilCompleted()
        // the live frame shares the intermediate, make sure it gets redrawn w/ its own (debanded) decode
        needsRedraw = true

        let bytesPerRow = source.width * 8
        var pixels = Data(count: bytesPerRow * source.height)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            target.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, source.width, source.height), mipmapLevel: 0)
        }
        withExtendedLifetime(source.cvTextures) {}
        return SnapshotImage(width: source.width, height: source.height, bytesPerRow: bytesPerRow, pixels: pixels, format: format, transfer: source.transfer)
    }
}

// MARK: - pixel buffer colour attachments

private struct ColorAttachments {
    var transfer: ContentTransfer?
    var matrix: YCbCrMatrix?
    var primaries2020 = false
    var chromaLocation: CFString?

    init(_ buffer: CVPixelBuffer) {
        if let value = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String {
            switch value as CFString {
            case kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ: transfer = .pq
            case kCVImageBufferTransferFunction_ITU_R_2100_HLG: transfer = .hlg
            default: transfer = nil
            }
        }
        if let value = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            switch value as CFString {
            case kCVImageBufferYCbCrMatrix_ITU_R_2020: matrix = .bt2020
            case kCVImageBufferYCbCrMatrix_ITU_R_601_4: matrix = .bt601
            case kCVImageBufferYCbCrMatrix_ITU_R_709_2: matrix = .bt709
            default: matrix = nil
            }
        }
        if let value = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String {
            primaries2020 = (value as CFString) == kCVImageBufferColorPrimaries_ITU_R_2020
        }
        if let value = CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String {
            chromaLocation = value as CFString
        }
    }
}

// MARK: - snapshot writer

enum SnapshotWriter {
    struct WriteError: LocalizedError {
        let errorDescription: String?
    }

    // bumps per write so two snapshots in the same millisecond can't collide either
    private static let counter = OSAllocatedUnfairLock(initialState: 0)

    static func write(_ image: SnapshotImage) throws -> URL {
        let folder = try outputFolder()
        let isPNG = image.format == .pqPNG16
        let fileExtension = isPNG ? "png" : "tiff"

        let colorSpaceName = isPNG ? CGColorSpace.itur_2100_PQ : CGColorSpace.extendedLinearITUR_2020
        guard let colorSpace = CGColorSpace(name: colorSpaceName),
              let provider = CGDataProvider(data: image.pixels as CFData) else {
            throw WriteError(errorDescription: "couldn't build the image buffer")
        }
        var bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        bitmapInfo.insert(.byteOrder16Little)
        if !isPNG { bitmapInfo.insert(.floatComponents) }
        guard let cgImage = CGImage(width: image.width, height: image.height, bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: image.bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo,
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw WriteError(errorDescription: "couldn't wrap the frame as a 16 bit image")
        }

        // encode into a hidden sibling first, then move it into place: a crash / full disk mid write never
        // leaves a truncated png w/ the real name, and the move refuses to clobber an existing file
        let temporary = folder.appendingPathComponent(".prismhdr-\(UUID().uuidString).\(fileExtension).partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let type = (isPNG ? UTType.png : UTType.tiff).identifier as CFString
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type, 1, nil) else {
            throw WriteError(errorDescription: "couldn't create the snapshot file")
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw WriteError(errorDescription: "couldn't encode the snapshot")
        }

        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)
            .time(includingFractionalSeconds: true).timeSeparator(.omitted))
            .replacingOccurrences(of: ".", with: "-")
        for _ in 0..<32 {
            let sequence = counter.withLock { value -> Int in
                value += 1
                return value
            }
            let name = String(format: "PrismHDR-%@-%04d-%@", stamp, sequence % 10_000, image.transfer.label)
            let url = folder.appendingPathComponent(name).appendingPathExtension(fileExtension)
            do {
                try FileManager.default.moveItem(at: temporary, to: url)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw WriteError(errorDescription: "couldn't find a free snapshot file name")
    }

    private static func outputFolder() throws -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        let folder = pictures.appendingPathComponent("PrismHDR", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

// MARK: - display tracking

@MainActor
@Observable
final class DisplayMonitor {
    private(set) var screenName = "—"
    private(set) var currentHeadroom: Double = 1
    private(set) var potentialHeadroom: Double = 1
    private(set) var referenceHeadroom: Double = 1
    private(set) var maximumFramesPerSecond = 60
    // slowest the panel can refresh: 48 on a 48-144 hz vrr screen, == the max on a fixed rate one
    private(set) var minimumFramesPerSecond: Double = 60
    private(set) var maximumRefreshFramesPerSecond: Double = 60

    var supportsHDR: Bool { potentialHeadroom > 1.01 }

    func update(from screen: NSScreen?) {
        guard let screen else { return }
        let name = screen.localizedName
        let current = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
        let potential = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        let reference = Double(screen.maximumReferenceExtendedDynamicRangeColorComponentValue)
        let fps = screen.maximumFramesPerSecond
        let fastest = screen.minimumRefreshInterval > 0 ? 1 / screen.minimumRefreshInterval : Double(fps)
        let slowest = screen.maximumRefreshInterval > 0 ? 1 / screen.maximumRefreshInterval : fastest
        // only write on change so observers don't churn twice a second for nothing
        if name != screenName { screenName = name }
        if abs(current - currentHeadroom) > 0.005 { currentHeadroom = current }
        if abs(potential - potentialHeadroom) > 0.005 { potentialHeadroom = potential }
        if abs(reference - referenceHeadroom) > 0.005 { referenceHeadroom = reference }
        if fps != maximumFramesPerSecond { maximumFramesPerSecond = fps }
        if abs(fastest - maximumRefreshFramesPerSecond) > 0.01 { maximumRefreshFramesPerSecond = fastest }
        if abs(slowest - minimumFramesPerSecond) > 0.01 { minimumFramesPerSecond = slowest }
    }
}

// MARK: - canvas view

final class MetalCanvasView: NSView {
    let metalLayer = CAMetalLayer()
    var onDrawableSizeChange: ((CGSize) -> Void)?
    var onScreenChange: ((NSScreen?) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {}

    // let every click / hover fall thru to the swiftui overlay sitting on top
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(screenDidChange), name: NSWindow.didChangeScreenNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(screenDidChange), name: NSWindow.didChangeBackingPropertiesNotification, object: window)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenDidChange), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        screenDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    @objc private func screenDidChange() {
        updateDrawableSize()
        onScreenChange?(window?.screen)
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width >= 1, size.height >= 1 else { return }
        onDrawableSizeChange?(size)
    }
}

struct HDRCanvas: NSViewRepresentable {
    let renderer: HDRRenderer
    let display: DisplayMonitor

    final class Coordinator {
        let renderer: HDRRenderer
        var reference: MetalLayerReference?

        init(renderer: HDRRenderer) {
            self.renderer = renderer
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(renderer: renderer)
    }

    func makeNSView(context: Context) -> MetalCanvasView {
        let view = MetalCanvasView(frame: .zero)
        let renderer = renderer
        let display = display
        view.onDrawableSizeChange = { size in
            renderer.enqueue { $0.setDrawableSize(size) }
        }
        view.onScreenChange = { screen in
            display.update(from: screen)
        }
        let reference = MetalLayerReference(layer: view.metalLayer)
        context.coordinator.reference = reference
        renderer.enqueue { $0.attach(reference) }
        return view
    }

    func updateNSView(_ nsView: MetalCanvasView, context: Context) {}

    // the view is going away: stop the display link + let go of the layer so nothing keeps rendering into
    // (or retaining) a dead view's drawables
    static func dismantleNSView(_ nsView: MetalCanvasView, coordinator: Coordinator) {
        nsView.onDrawableSizeChange = nil
        nsView.onScreenChange = nil
        if let reference = coordinator.reference {
            coordinator.renderer.enqueue { $0.detachLayer(reference) }
            coordinator.reference = nil
        }
    }
}
