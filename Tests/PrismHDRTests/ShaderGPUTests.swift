import CoreVideo
import Foundation
import Metal
import Testing
@testable import PrismHDRCore

// runs the real HDRShaders.metal on the gpu: compiled from source straight out of the app target, fed
// uniforms built by the same PrismHDRCore code the renderer uses, rendered into rgba32Float so nothing
// gets quantized on the way back. pins the colour decisions down where they actually execute, not just
// in the cpu mirror

private let shaderURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../../Sources/PrismHDR/Shaders/HDRShaders.metal")
    .standardizedFileURL

private enum GPUTestError: Error, CustomStringConvertible {
    case setup(String)

    var description: String {
        switch self {
        case .setup(let message): message
        }
    }
}

private final class ShaderHarness {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let decode: MTLComputePipelineState
    let summarize: MTLComputePipelineState
    let summarizeCoarse: MTLComputePipelineState
    let present: MTLRenderPipelineState
    let emptyLevel: MTLTexture

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw GPUTestError.setup("no metal device") }
        guard let queue = device.makeCommandQueue() else { throw GPUTestError.setup("no command queue") }
        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: MTLCompileOptions())
        guard let decodeFunction = library.makeFunction(name: "decodeToIntermediate"),
              let summarizeFunction = library.makeFunction(name: "debandSummarize"),
              let coarseFunction = library.makeFunction(name: "debandSummarizeCoarse"),
              let vertex = library.makeFunction(name: "fullscreenVertex"),
              let fragment = library.makeFunction(name: "presentFragment") else {
            throw GPUTestError.setup("shader entry points missing")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        self.device = device
        self.queue = queue
        self.decode = try device.makeComputePipelineState(function: decodeFunction)
        self.summarize = try device.makeComputePipelineState(function: summarizeFunction)
        self.summarizeCoarse = try device.makeComputePipelineState(function: coarseFunction)
        self.present = try device.makeRenderPipelineState(descriptor: descriptor)
        let emptyDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
        emptyDescriptor.usage = .shaderRead
        emptyDescriptor.storageMode = .private
        guard let empty = device.makeTexture(descriptor: emptyDescriptor) else { throw GPUTestError.setup("no placeholder texture") }
        self.emptyLevel = empty
    }

    // macos 27 is apple silicon only (unified memory), managed storage is a deprecated no-op there
    private var uploadStorage: MTLStorageMode { .shared }

    // rgba32Float texture -> [row][column] pixels, via a blit so the target can stay private
    private func readBack(_ texture: MTLTexture, commandBuffer: MTLCommandBuffer) throws -> [[SIMD4<Float>]] {
        let bytesPerRow = texture.width * MemoryLayout<SIMD4<Float>>.stride
        guard let buffer = device.makeBuffer(length: bytesPerRow * texture.height, options: .storageModeShared),
              let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUTestError.setup("no readback buffer") }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * texture.height)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        let pointer = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: texture.width * texture.height)
        return (0..<texture.height).map { row in
            (0..<texture.width).map { column in pointer[row * texture.width + column] }
        }
    }

    private func makeTarget(width: Int, height: Int, usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUTestError.setup("no target texture") }
        return texture
    }

    // pass 2 over a flat field of one non-linear signal value
    func present(signal: SIMD3<Float>, uniforms: PresentUniforms, size: Int = 32) throws -> [[SIMD4<Float>]] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: size, height: size, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = uploadStorage
        guard let source = device.makeTexture(descriptor: descriptor) else { throw GPUTestError.setup("no source texture") }
        let texels = [SIMD4<Float>](repeating: SIMD4(signal, 1), count: size * size)
        texels.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: size * MemoryLayout<SIMD4<Float>>.stride)
        }
        let target = try makeTarget(width: size, height: size, usage: .renderTarget)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUTestError.setup("no command buffer") }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: -1, green: -1, blue: -1, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { throw GPUTestError.setup("no render encoder") }
        var uniforms = uniforms
        encoder.setRenderPipelineState(present)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PresentUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return try readBack(target, commandBuffer: commandBuffer)
    }

    // pass 1 over a real IOSurface backed cvpixelbuffer, mapped thru CVMetalTextureCache exactly like the app
    func decodePacked(fourCC: OSType, layout: SourceLayout, rows: [[UInt8]], width: Int) throws -> [[SIMD4<Float>]] {
        let height = rows.count
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, fourCC, attributes as CFDictionary, &created) == kCVReturnSuccess,
              let pixelBuffer = created else { throw GPUTestError.setup("no \(FourCC.string(fourCC)) pixel buffer") }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let base = CVPixelBufferGetBaseAddress(pixelBuffer)!
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for (row, bytes) in rows.enumerated() {
            bytes.withUnsafeBytes { source in
                (base + row * stride).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw GPUTestError.setup("no texture cache")
        }
        let packedWidth = SourceLayout.packedTextureWidth(lumaWidth: width, bytesPerRow: stride)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rgba8Unorm,
                                                               packedWidth, height, 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let plane0 = CVMetalTextureGetTexture(cvTexture) else {
            throw GPUTestError.setup("couldn't map \(FourCC.string(fourCC)) as rgba8Unorm (\(status))")
        }

        let output = try makeTarget(width: width, height: height, usage: .shaderWrite)
        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUTestError.setup("no compute encoder") }
        var uniforms = DecodeUniforms.make(transform: .identity, width: width, height: height, layout: layout,
                                           chromaNudge: .zero, deband: .off, bitDepth: 8, containerBits: 8,
                                           frameIndex: 0, seed: 0)
        encoder.setComputePipelineState(decode)
        encoder.setTexture(plane0, index: 0)
        encoder.setTexture(plane0, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setTexture(emptyLevel, index: 3)
        encoder.setTexture(emptyLevel, index: 4)
        encoder.setBytes(&uniforms, length: MemoryLayout<DecodeUniforms>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(decode.threadExecutionWidth, width), height: 1, depth: 1))
        encoder.endEncoding()
        let pixels = try readBack(output, commandBuffer: commandBuffer)
        withExtendedLifetime(cvTexture) {}
        return pixels
    }

    private func upload(_ format: MTLPixelFormat, width: Int, height: Int, bytesPerPixel: Int, bytes: [UInt8]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = uploadStorage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUTestError.setup("no \(format) texture") }
        bytes.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: width * bytesPerPixel)
        }
        return texture
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(min(pipeline.maxTotalThreadsPerThreadgroup / threadWidth, 16), 1)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: threadWidth, height: threadHeight, depth: 1))
    }

    // the renderer's nv12 path end to end: 8 bit luma + 4:2:0 chroma planes -> (deband summary pyramid when
    // the uniforms ask for it) -> decode, all in one serial compute encoder just like encodeDecode
    func decodeNV12(luma: [[UInt8]], chroma: (cb: UInt8, cr: UInt8) = (128, 128), uniforms: DecodeUniforms) throws -> [[SIMD4<Float>]] {
        let height = luma.count
        let width = luma[0].count
        let plane0 = try upload(.r8Unorm, width: width, height: height, bytesPerPixel: 1, bytes: luma.flatMap { $0 })
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        let plane1 = try upload(.rg8Unorm, width: chromaWidth, height: chromaHeight, bytesPerPixel: 2,
                                bytes: [UInt8]((0..<(chromaWidth * chromaHeight)).flatMap { _ in [chroma.cb, chroma.cr] }))
        let output = try makeTarget(width: width, height: height, usage: .shaderWrite)

        func level(_ size: (width: Int, height: Int)) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: size.width, height: size.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUTestError.setup("no deband level") }
            return texture
        }
        let fineSize = DecodeUniforms.debandLevelSize(width: width, height: height, block: DecodeUniforms.debandBlock)
        let coarseSize = DecodeUniforms.debandLevelSize(width: fineSize.width, height: fineSize.height,
                                                        block: DecodeUniforms.debandCoarseBlock / DecodeUniforms.debandBlock)
        let level8 = try level(fineSize)
        let level32 = try level(coarseSize)

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUTestError.setup("no compute encoder") }
        var uniforms = uniforms
        if uniforms.isDebandEnabled {
            encoder.setComputePipelineState(summarize)
            encoder.setTexture(plane0, index: 0)
            encoder.setTexture(plane1, index: 1)
            encoder.setTexture(level8, index: 2)
            encoder.setBytes(&uniforms, length: MemoryLayout<DecodeUniforms>.stride, index: 0)
            dispatch(encoder, summarize, width: level8.width, height: level8.height)
            encoder.setComputePipelineState(summarizeCoarse)
            encoder.setTexture(level8, index: 0)
            encoder.setTexture(level32, index: 1)
            dispatch(encoder, summarizeCoarse, width: level32.width, height: level32.height)
        }
        encoder.setComputePipelineState(decode)
        encoder.setTexture(plane0, index: 0)
        encoder.setTexture(plane1, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setTexture(uniforms.isDebandEnabled ? level8 : emptyLevel, index: 3)
        encoder.setTexture(uniforms.isDebandEnabled ? level32 : emptyLevel, index: 4)
        encoder.setBytes(&uniforms, length: MemoryLayout<DecodeUniforms>.stride, index: 0)
        dispatch(encoder, decode, width: width, height: height)
        encoder.endEncoding()
        return try readBack(output, commandBuffer: commandBuffer)
    }

    // pass 2 over a full image of non-linear signal values (row major, width x height), rendered 1:1 into a
    // same size target, the live renderer's encodePresent w/ the viewport filling the drawable
    func present(image texels: [SIMD4<Float>], width: Int, height: Int, uniforms: PresentUniforms) throws -> [[SIMD4<Float>]] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = uploadStorage
        guard let source = device.makeTexture(descriptor: descriptor) else { throw GPUTestError.setup("no source texture") }
        texels.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride)
        }
        let target = try makeTarget(width: width, height: height, usage: .renderTarget)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUTestError.setup("no command buffer") }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: -1, green: -1, blue: -1, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { throw GPUTestError.setup("no render encoder") }
        var uniforms = uniforms
        encoder.setRenderPipelineState(present)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PresentUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return try readBack(target, commandBuffer: commandBuffer)
    }
}

private let hasGPU = MTLCreateSystemDefaultDevice() != nil

@Suite("gpu shaders (HDRShaders.metal)", .enabled(if: hasGPU, "needs a metal device"), .serialized)
struct ShaderGPUTests {
    private func settings(paper: Double, boost: Double = 0) -> RenderSettings {
        var s = RenderSettings()
        s.paperWhiteNits = paper
        s.sdrHighlightBoost = boost
        s.scalingFilter = .nearest
        s.sharpness = 0
        s.splitCompare = false
        s.falseColorHeatmap = false
        return s
    }

    private func uniforms(transfer: ContentTransfer, primaries2020: Bool, settings: RenderSettings, headroom: Double,
                          maxCLL: Double? = nil, size: Int = 32) -> PresentUniforms {
        let target = EDR.targetPeakNits(headroom: headroom, paperWhiteNits: settings.paperWhiteNits)
        let sourcePeak = EDR.effectiveSourcePeakNits(transfer: transfer, maxCLL: maxCLL, masteringMax: nil,
                                                     paperWhiteNits: settings.paperWhiteNits, targetPeakNits: target,
                                                     sdrHighlightBoost: settings.sdrHighlightBoost)
        return PresentUniforms.make(sourceWidth: size, sourceHeight: size, viewportWidth: Double(size), viewportHeight: Double(size),
                                    transfer: transfer, primaries2020: primaries2020, output: .linearEDR, settings: settings,
                                    targetPeakNits: target, sourcePeakNits: sourcePeak, frameIndex: 1)
    }

    // live output carries a +-0.5 lsb 10 bit pq dither, so every pixel sits within ~0.6% of the true value
    // and the field average lands much closer
    private func expectField(_ pixels: [[SIMD4<Float>]], equals expected: SIMD3<Double>, pixelTolerance: Double = 0.008,
                             meanTolerance: Double = 0.002, _ label: String) {
        var sum = SIMD3<Double>(repeating: 0)
        var count = 0.0
        var worst = 0.0
        for row in pixels {
            for pixel in row {
                let value = SIMD3<Double>(Double(pixel.x), Double(pixel.y), Double(pixel.z))
                sum += value
                count += 1
                for channel in 0..<3 {
                    let error = abs(value[channel] - expected[channel]) / max(abs(expected[channel]), 1e-3)
                    worst = max(worst, error)
                }
            }
        }
        let mean = sum / max(count, 1)
        #expect(worst <= pixelTolerance, "\(label): worst pixel off by \(worst * 100)% (expected \(expected))")
        for channel in 0..<3 {
            let error = abs(mean[channel] - expected[channel]) / max(abs(expected[channel]), 1e-3)
            #expect(error <= meanTolerance, "\(label): mean \(mean) vs \(expected)")
        }
    }

    @Test("sdr white is 1.0 edr at 1x headroom")
    func sdrWhite() throws {
        let harness = try ShaderHarness()
        for paper in [100.0, 203.0] {
            let s = settings(paper: paper)
            let pixels = try harness.present(signal: SIMD3(repeating: 1), uniforms: uniforms(transfer: .sdr, primaries2020: false, settings: s, headroom: 1))
            expectField(pixels, equals: SIMD3(repeating: 1), "sdr white @ \(paper) nits")
        }
    }

    @Test("hlg peak white renders at the 1000 nit hlg display peak (5.0 at 200 nit paper, 5x headroom)")
    func hlgPeak() throws {
        let harness = try ShaderHarness()
        let pixels = try harness.present(signal: SIMD3(repeating: 1),
                                         uniforms: uniforms(transfer: .hlg, primaries2020: true, settings: settings(paper: 200), headroom: 5))
        expectField(pixels, equals: SIMD3(repeating: 5), "hlg peak")
    }

    @Test("pq 1000 nits w/ maxcll 1000 lands on 5.0, no roll-off")
    func pqThousand() throws {
        let harness = try ShaderHarness()
        let signal = Float(PQ.inverseEOTF(nits: 1000))
        let pixels = try harness.present(signal: SIMD3(repeating: signal),
                                         uniforms: uniforms(transfer: .pq, primaries2020: true, settings: settings(paper: 200), headroom: 5, maxCLL: 1000))
        // float32 pq math on the gpu + the dither, a hair looser than the sdr / hlg cases
        expectField(pixels, equals: SIMD3(repeating: 5), pixelTolerance: 0.012, meanTolerance: 0.004, "pq 1000")
    }

    @Test("gpu matches the cpu reference for coloured signals in every transfer")
    func matchesReference() throws {
        let harness = try ShaderHarness()
        let cases: [(ContentTransfer, Bool, SIMD3<Double>, Double, Double)] = [
            (.pq, true, SIMD3(0.45, 0.62, 0.30), 4, 0),
            (.pq, true, SIMD3(0.85, 0.70, 0.20), 3, 0),   // above the knee, really rolled off
            (.hlg, true, SIMD3(0.75, 0.50, 0.25), 4, 0),
            (.sdr, false, SIMD3(0.90, 0.40, 0.70), 1, 0),
            (.sdr, false, SIMD3(0.95, 0.95, 0.90), 5, 1),  // boosted highlight
        ]
        for (transfer, primaries2020, signal, headroom, boost) in cases {
            let s = settings(paper: 203, boost: boost)
            let expected = DisplayPipelineReference.linearEDR(signal: signal, transfer: transfer, primaries2020: primaries2020,
                                                              settings: s, headroom: headroom)
            let pixels = try harness.present(signal: SIMD3<Float>(Float(signal.x), Float(signal.y), Float(signal.z)),
                                             uniforms: uniforms(transfer: transfer, primaries2020: primaries2020, settings: s, headroom: headroom))
            expectField(pixels, equals: expected, pixelTolerance: 0.015, meanTolerance: 0.005, "\(transfer) \(signal)")
        }
    }

    // MARK: liquid portal

    // a neutral (r = g = b) pq horizon: 160 nit sky w/ 1 nit posts, a 1 nit ground w/ 160 nit rails. nothing
    // is coloured, so any r != b on screen is dispersion, and nothing reaches 1.2 edr at 200 nit paper even
    // through the caustic gain (<= 1.42x), so anything that does is a specular highlight. the emblem's
    // neighbourhood (640, 296) +- 64 px is flat sky
    static func horizonPattern(width: Int, height: Int) -> [SIMD4<Float>] {
        let sky = Float(PQ.inverseEOTF(nits: 160))
        let dark = Float(PQ.inverseEOTF(nits: 1))
        var texels = [SIMD4<Float>](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let post = (x - 64).quotientAndRemainder(dividingBy: 160)
                let onPost = x >= 64 && post.remainder < 32
                let rail = y % 64 < 12
                let v: Float = y < height / 2 ? (onPost ? dark : sky) : (rail ? sky : dark)
                texels[y * width + x] = SIMD4(v, v, v, 1)
            }
        }
        return texels
    }

    private func portalUniforms(width: Int, height: Int, output: PresentOutput = .linearEDR) -> PresentUniforms {
        let s = settings(paper: 200)
        let target = EDR.targetPeakNits(headroom: 5, paperWhiteNits: 200)
        let sourcePeak = EDR.effectiveSourcePeakNits(transfer: .pq, maxCLL: 1000, masteringMax: nil, paperWhiteNits: 200,
                                                     targetPeakNits: target, sdrHighlightBoost: 0)
        return PresentUniforms.make(sourceWidth: width, sourceHeight: height, viewportWidth: Double(width),
                                    viewportHeight: Double(height), transfer: .pq, primaries2020: true, output: output,
                                    settings: s, targetPeakNits: target, sourcePeakNits: sourcePeak, frameIndex: 7)
    }

    // at rest (iris exactly 0 or 1) or in a snapshot the portal must cost nothing + change nothing: bit
    // identical to the plain present path w/ the portal vectors zeroed
    @Test("portal at rest / in a snapshot is bit identical to the plain present path")
    func portalAtRestBitIdentical() throws {
        let harness = try ShaderHarness()
        let w = 320, h = 200
        let image = Self.horizonPattern(width: w, height: h)
        let geom = SIMD4<Float>(Float(w), Float(h), 160, 74)
        for output in [PresentOutput.linearEDR, .nativePQ, .snapshotLinear, .snapshotPQ] {
            let plain = try harness.present(image: image, width: w, height: h, uniforms: portalUniforms(width: w, height: h, output: output))
            var cases: [(String, SIMD4<Float>)] = [("closed", SIMD4(0, 137, 1, 1)), ("open", SIMD4(1, 137, 1, 0))]
            // a snapshot never carries the portal, even mid sweep
            if output.isSnapshot { cases.append(("mid sweep snapshot", SIMD4(0.45, 137, 1, 0.5))) }
            for (label, portal) in cases {
                var u = portalUniforms(width: w, height: h, output: output)
                u.portal = portal
                u.portalGeom = geom
                let pixels = try harness.present(image: image, width: w, height: h, uniforms: u)
                var differing = 0
                for (a, b) in zip(plain.joined(), pixels.joined()) where a != b { differing += 1 }
                #expect(differing == 0, "\(output) \(label): \(differing) pixels differ from the plain path")
            }
        }
    }

    // mid sweep the live picture is bent + lit by the water: finite, never negative, rgb split (dispersion)
    // along the refracted edges, a true hdr specular gleam past 1.2 edr on a lit crest (inside the display's
    // headroom), and the calm interior far behind the front reads as the untouched picture
    @Test("portal refracts + gleams the live picture in true hdr", arguments: [Float(0), 137, 433.3])
    func portalRefractsAndGleamsInHDR(t: Float) throws {
        let harness = try ShaderHarness()
        let w = 1280, h = 800
        let image = Self.horizonPattern(width: w, height: h)
        let plainUniforms = portalUniforms(width: w, height: h)
        let plain = try harness.present(image: image, width: w, height: h, uniforms: plainUniforms)
        var u = plainUniforms
        u.portal = SIMD4(0.45, t, 1, 0.5)
        u.portalGeom = SIMD4(Float(w), Float(h), 640, 296)
        let pixels = try harness.present(image: image, width: w, height: h, uniforms: u)

        var bad = 0, split = 0
        var brightest: Float = 0, worstSplit: Float = 0
        for row in pixels {
            for p in row {
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite, min(p.x, min(p.y, p.z)) >= 0 else { bad += 1; continue }
                brightest = max(brightest, max(p.x, max(p.y, p.z)))
                // the softbox tints are blue >= red, the source is neutral: red over blue can only be dispersion
                if p.x - p.z > 0.02 { split += 1 }
                worstSplit = max(worstSplit, abs(p.x - p.z))
            }
        }
        #expect(bad == 0, "t=\(t): \(bad) nan / inf / negative pixels")
        #expect(split >= 300, "t=\(t): only \(split) pixels show a red / blue refraction split")
        #expect(worstSplit > 0.08, "t=\(t): dispersion too faint (max |r - b| \(worstSplit))")
        #expect(brightest > 1.2, "t=\(t): no hdr specular gleam (brightest \(brightest) edr)")
        // 1000 nit target at 200 nit paper = 5.0 edr headroom
        #expect(brightest <= 5.0 + 0.01, "t=\(t): the gleam overshoots the display headroom (\(brightest))")

        // the calm interior: 40 px around the emblem, ~380 px behind the front, matches the unwarped picture
        var worstInterior: Float = 0
        for y in (296 - 40)...(296 + 40) {
            for x in (640 - 40)...(640 + 40) where (x - 640) * (x - 640) + (y - 296) * (y - 296) <= 1600 {
                let a = pixels[y][x], b = plain[y][x]
                worstInterior = max(worstInterior, abs(a.y - b.y) / max(b.y, 1e-3))
            }
        }
        #expect(worstInterior < 0.06, "t=\(t): the calm interior drifts \(worstInterior * 100)% from the source")
    }

    // 4 pairs: neutral, neutral, saturated, neutral. returns the packed bytes for one row
    private static let pairs: [(y0: UInt8, cb: UInt8, y1: UInt8, cr: UInt8)] = [
        (16, 128, 40, 128),
        (64, 128, 90, 128),
        (120, 30, 150, 240),
        (200, 128, 235, 128),
    ]

    private static func row(fourCC: OSType, lumaOffset: UInt8) -> [UInt8] {
        pairs.flatMap { pair -> [UInt8] in
            let y0 = pair.y0 &+ lumaOffset
            let y1 = pair.y1 &+ lumaOffset
            return fourCC == FourCC.uyvy ? [pair.cb, y0, pair.cr, y1] : [y0, pair.cb, y1, pair.cr]
        }
    }

    @Test("packed 4:2:2 unpacks at half width w/ linear chroma + zero chroma trail",
          arguments: [(FourCC.yuvs, SourceLayout.packedYUVS), (FourCC.uyvy, SourceLayout.packed2VUY)])
    func packedUnpack(fourCC: OSType, layout: SourceLayout) throws {
        let harness = try ShaderHarness()
        let rows = [Self.row(fourCC: fourCC, lumaOffset: 0), Self.row(fourCC: fourCC, lumaOffset: 5)]
        let pixels = try harness.decodePacked(fourCC: fourCC, layout: layout, rows: rows, width: 8)

        // (y, cb, cr) per pixel: even pixels use their own pair's chroma, odd ones sit halfway to the next
        // pair's, and the last odd pixel (nothing to the right) keeps its own
        let expected: [(UInt8, Double, Double)] = [
            (16, 128, 128), (40, 128, 128),
            (64, 128, 128), (90, 79, 184),
            (120, 30, 240), (150, 79, 184),
            (200, 128, 128), (235, 128, 128),
        ]
        for (rowIndex, offset) in [(0, UInt8(0)), (1, UInt8(5))] {
            for (x, value) in expected.enumerated() {
                let pixel = pixels[rowIndex][x]
                let luma = Double(value.0 &+ offset) / 255
                #expect(abs(Double(pixel.x) - luma) < 1e-5, "\(FourCC.string(fourCC)) row \(rowIndex) px \(x) luma \(pixel.x) != \(luma)")
                #expect(abs(Double(pixel.y) - value.1 / 255) < 1e-5, "\(FourCC.string(fourCC)) px \(x) cb \(pixel.y * 255)")
                #expect(abs(Double(pixel.z) - value.2 / 255) < 1e-5, "\(FourCC.string(fourCC)) px \(x) cr \(pixel.z * 255)")
            }
            // the saturated pair only reaches its own pixels + the odd neighbour on its left: everything
            // else is exactly neutral, no smear
            for x in [0, 1, 2, 6, 7] {
                #expect(pixels[rowIndex][x].y == Float(128) / 255 && pixels[rowIndex][x].z == Float(128) / 255,
                        "\(FourCC.string(fourCC)) chroma trail at px \(x)")
            }
        }
    }
}

// MARK: - mip guided deband

// the dark scene banding fix, checked on the gpu w/ synthetic 8 bit nv12 frames. everything is measured in
// 8 bit luma code values (output.x * 255 w/ the identity decode transform)
@Suite("gpu mip guided deband (HDRShaders.metal)", .enabled(if: hasGPU, "needs a metal device"), .serialized)
struct DebandGPUTests {
    static let width = 512
    static let height = 96

    private func uniforms(_ parameters: DebandParameters, transform: YCbCrDecodeTransform = .identity,
                          range: QuantizationRange = .limited, frame: UInt32 = 1) -> DecodeUniforms {
        DecodeUniforms.make(transform: transform, width: Self.width, height: Self.height, layout: .biplanar,
                            chromaNudge: .zero, deband: parameters, bitDepth: 8, containerBits: 8, range: range,
                            frameIndex: frame, seed: 1234)
    }

    private func image(_ value: (Int, Int) -> Int) -> [[UInt8]] {
        (0..<Self.height).map { y in (0..<Self.width).map { x in UInt8(clamping: value(x, y)) } }
    }

    private func codes(_ pixels: [[SIMD4<Float>]], row: Int) -> [Double] {
        pixels[row].map { Double($0.x) * 255 }
    }

    private func maxStep(_ values: [Double], in range: Range<Int>) -> Double {
        range.dropFirst().map { abs(values[$0] - values[$0 - 1]) }.max() ?? 0
    }

    private func noGrain(_ strength: DebandStrength) -> DebandParameters {
        var parameters = strength.parameters
        parameters.grainCodes = 0
        return parameters
    }

    // pq shadows: y 16 (black) .. 40 over 512 px, one band every ~21 px. exactly what a dark night sky looks
    // like coming out of the 4k x as 8 bit pq
    private func darkRamp(_ x: Int, _ y: Int) -> Int {
        Int((16 + 24 * Double(x) / Double(Self.width - 1)).rounded())
    }

    @Test("dark pq gradient: 1 code bands become a smooth ramp (max step < 0.15 codes, was 1.0)")
    func darkGradientSmooth() throws {
        let harness = try ShaderHarness()
        let source = image(darkRamp)
        let interior = 32..<(Self.width - 32)

        let raw = codes(try harness.decodeNV12(luma: source, uniforms: uniforms(.off)), row: 48)
        let rawStep = maxStep(raw, in: interior)
        #expect(rawStep > 0.99, "the test ramp should really be banded, max step \(rawStep)")

        for strength in [DebandStrength.subtle, .medium, .strong] {
            let smoothed = codes(try harness.decodeNV12(luma: source, uniforms: uniforms(noGrain(strength))), row: 48)
            let step = maxStep(smoothed, in: interior)
            #expect(step < 0.15, "\(strength): max adjacent step \(step) codes")
            // smoothing, not shifting: the ramp keeps its brightness
            let meanShift = interior.map { smoothed[$0] - raw[$0] }.reduce(0, +) / Double(interior.count)
            #expect(abs(meanShift) < 0.1, "\(strength): mean moved \(meanShift) codes")
            // and never by more than a band's worth anywhere
            let worst = interior.map { abs(smoothed[$0] - raw[$0]) }.max() ?? 0
            #expect(worst < 0.75, "\(strength): a pixel moved \(worst) codes")
        }
    }

    @Test("3 code edge in a dark gradient: the ramp smooths, the edge stays put (no bleeding)")
    func edgePreserved() throws {
        let harness = try ShaderHarness()
        let edge = 203 // deliberately not on an 8 / 32 px block boundary
        let source = image { x, _ in Int((20 + 6 * Double(x) / Double(Self.width - 1)).rounded()) + (x >= edge ? 3 : 0) }
        let input = source[48].map(Double.init)
        for strength in [DebandStrength.subtle, .strong] {
            let out = codes(try harness.decodeNV12(luma: source, uniforms: uniforms(noGrain(strength))), row: 48)
            let step = out[edge] - out[edge - 1]
            #expect(step >= 2.5, "\(strength): edge step shrank to \(step) codes")
            for x in (edge - 16)..<edge {
                #expect(out[x] - input[x] < 0.6, "\(strength): dark side px \(x) pulled up \(out[x] - input[x]) codes")
            }
            for x in edge..<(edge + 16) {
                #expect(input[x] - out[x] < 0.6, "\(strength): bright side px \(x) pulled down \(input[x] - out[x]) codes")
            }
        }
        // a hard 3 code edge between two flat fields is left completely alone (bit exact w/o grain)
        let flatEdge = image { x, _ in x >= edge ? 33 : 30 }
        let exact = try harness.decodeNV12(luma: flatEdge, uniforms: uniforms(noGrain(.strong)))
        for row in [0, 47, 95] {
            for x in 0..<Self.width {
                #expect(abs(Double(exact[row][x].x) * 255 - Double(flatEdge[row][x])) < 0.01, "flat edge px \(x) row \(row)")
            }
        }
        // w/ grain on, the flat fields only get the zero mean dither (never more than its amplitude), the edge
        // keeps its full 3 codes
        let grainCodes = DebandStrength.strong.parameters.grainCodes
        let dithered = try harness.decodeNV12(luma: flatEdge, uniforms: uniforms(DebandStrength.strong.parameters, frame: 5))
        for row in [0, 47, 95] {
            let line = codes(dithered, row: row)
            for x in 0..<Self.width {
                #expect(abs(line[x] - Double(flatEdge[row][x])) <= grainCodes + 0.01, "dithered px \(x) row \(row)")
            }
            #expect(line[edge] - line[edge - 1] >= 3 - 2 * grainCodes - 0.02, "row \(row) edge step \(line[edge] - line[edge - 1])")
        }
    }

    @Test("2 code fine texture survives bit exact in shadows + midtones (no plastic smearing)", arguments: [28, 120])
    func texturePreserved(base: Int) throws {
        let harness = try ShaderHarness()
        // pseudo random 0 / 2 code speckle, like film grain or fine foliage in a dark scene
        let source = image { x, y in
            var h = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663)
            h = (h ^ (h >> 13)) &* 1_274_126_177
            return base + ((h >> 7) & 1 == 0 ? 0 : 2)
        }
        for strength in [DebandStrength.subtle, .medium, .strong] {
            // grain on too: it only ever lands where something was actually smoothed
            let out = try harness.decodeNV12(luma: source, uniforms: uniforms(strength.parameters, frame: 9))
            var worst = 0.0
            for y in 0..<Self.height {
                for x in 0..<Self.width {
                    worst = max(worst, abs(Double(out[y][x].x) * 255 - Double(source[y][x])))
                }
            }
            #expect(worst < 0.02, "\(strength) @ y \(base): texture moved up to \(worst) codes")
        }
    }

    @Test("true black stays black: no lift, no grain fizz (limited + full range)")
    func blackFloor() throws {
        let harness = try ShaderHarness()
        let limitedBlack = image { _, _ in 16 }
        for frame in [UInt32(1), 2, 3, 17, 63] {
            let out = try harness.decodeNV12(luma: limitedBlack, uniforms: uniforms(DebandStrength.strong.parameters, frame: frame))
            let worst = out.joined().map { abs(Double($0.x) * 255 - 16) }.max() ?? 0
            #expect(worst < 1e-4, "frame \(frame): black moved \(worst) codes")
        }
        // thru the real limited range bt.2020 decode, pq black comes out as exactly 0.0 r'g'b'
        let transform = YCbCrDecodeTransform.make(matrix: .bt2020, range: .limited, bitDepth: 8, containerBits: 8)
        let rgb = try harness.decodeNV12(luma: limitedBlack, uniforms: uniforms(DebandStrength.strong.parameters, transform: transform, frame: 5))
        let brightest = rgb.joined().map { max($0.x, $0.y, $0.z) }.max() ?? 1
        #expect(brightest <= 1e-6, "limited black decoded to \(brightest)")

        let fullBlack = image { _, _ in 0 }
        let full = try harness.decodeNV12(luma: fullBlack, uniforms: uniforms(DebandStrength.strong.parameters, range: .full, frame: 7))
        #expect((full.joined().map(\.x).max() ?? 1) == 0, "full range black lifted")

        // the darkest band next to black still smooths, but black pixels never get grain on top
        let nearBlack = image { x, _ in x < 256 ? 16 : 17 }
        let near = codes(try harness.decodeNV12(luma: nearBlack, uniforms: uniforms(DebandStrength.strong.parameters, frame: 11)), row: 48)
        for x in 0..<160 {
            #expect(abs(near[x] - 16) < 1e-4, "px \(x) far from the band edge got lifted to \(near[x])")
        }
    }

    @Test("grain is zero mean over time: 64 frames average back to the clean deband")
    func grainZeroMean() throws {
        let harness = try ShaderHarness()
        let source = image(darkRamp)
        let clean = codes(try harness.decodeNV12(luma: source, uniforms: uniforms(noGrain(.strong))), row: 48)
        var sum = [Double](repeating: 0, count: Self.width)
        var widest = 0.0
        for frame in 0..<64 {
            let grained = codes(try harness.decodeNV12(luma: source, uniforms: uniforms(DebandStrength.strong.parameters, frame: UInt32(frame))), row: 48)
            for x in 0..<Self.width {
                sum[x] += grained[x]
                widest = max(widest, abs(grained[x] - clean[x]))
            }
        }
        let interior = 32..<(Self.width - 32)
        let bias = interior.map { sum[$0] / 64 - clean[$0] }
        let meanBias = bias.reduce(0, +) / Double(bias.count)
        #expect(abs(meanBias) < 0.02, "grain biased the picture by \(meanBias) codes")
        #expect((bias.map(abs).max() ?? 0) < 0.12, "per pixel temporal mean off by \(bias.map(abs).max() ?? 0)")
        // triangular grain never exceeds its amplitude
        #expect(widest <= DebandStrength.strong.parameters.grainCodes + 0.01, "grain peaked at \(widest) codes")
        #expect(widest > 0.05, "grain should actually be there on a smoothed ramp")
    }
}
