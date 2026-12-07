import CoreMedia
import CoreVideo
import Foundation
import PrismHDRCore
import QuartzCore

// synthetic 60 fps ST.2084 PQ BT.2020 HDR10 capture feed for `--demo` mode so every live control
// (calibration inspector, tone curve, paper white, debanding, sharpness, split sdr/hdr compare,
// false-color heatmap, and standby <-> live morphs) can be exercised without a capture card plugged in
final class DemoSignalGenerator: @unchecked Sendable {
    private let width = 1280
    private let height = 720
    private let renderer: HDRRenderer
    private let queue = DispatchQueue(label: "com.prismhdr.demo-signal", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var buffers: [CVPixelBuffer] = []
    private var basePixels: [UInt8] = []
    private var baseBytesPerRow = 0
    private var bufferIndex = 0
    private var frameCount: Int64 = 0

    // small precomputed PQ LUT (0...1500 nits -> 0...255) so per-frame specular highlights stay cheap
    private let pqLUT: [UInt8]

    init(renderer: HDRRenderer) {
        self.renderer = renderer
        self.pqLUT = (0...1500).map { nits in
            let code = PQ.oetf(nits: Double(nits))
            return UInt8(clamping: Int((code * 255.0).rounded()))
        }
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func startOnQueue() {
        guard timer == nil else { return }
        if buffers.isEmpty {
            prepareBuffers()
        }
        guard !buffers.isEmpty else { return }

        // emit the first frame immediately so live playback appears right away
        emitFrame()

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(16), repeating: .nanoseconds(16_666_667), leeway: .milliseconds(2))
        source.setEventHandler { [weak self] in
            self?.emitFrame()
        }
        timer = source
        source.resume()
    }

    private func prepareBuffers() {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var ring: [CVPixelBuffer] = []
        for _ in 0..<3 {
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                             kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard status == kCVReturnSuccess, let pb else { return }
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            ring.append(pb)
        }
        buffers = ring

        // render the static HDR10 landscape backdrop once: deep twilight sky (tests debanding),
        // crisp distant horizon lines (tests sharpness), and warm specular sun glow up to ~950 nits
        // (tests HDR10 tone mapping, paper white, split SDR/HDR compare, and heatmap)
        CVPixelBufferLockBaseAddress(ring[0], .readOnly)
        baseBytesPerRow = CVPixelBufferGetBytesPerRow(ring[0])
        CVPixelBufferUnlockBaseAddress(ring[0], .readOnly)

        var template = [UInt8](repeating: 0, count: baseBytesPerRow * height)
        let invW = 1.0 / Double(width)
        let invH = 1.0 / Double(height)

        for y in 0..<height {
            let v = Double(y) * invH
            let rowStart = y * baseBytesPerRow
            let horizon = 0.62
            let distH = v - horizon

            for x in 0..<width {
                let u = Double(x) * invW
                var rNits: Double
                var gNits: Double
                var bNits: Double

                if distH < 0 {
                    // deep obsidian -> twilight blue gradient with subtle horizon glow
                    let skyT = max(0, min(1, 1.0 - (-distH / horizon)))
                    let skyCurve = skyT * skyT
                    rNits = 0.6 + 18.0 * skyCurve * skyCurve
                    gNits = 1.4 + 34.0 * skyCurve
                    bNits = 3.5 + 82.0 * skyCurve

                    // glowing HDR10 sun / prism core just above the horizon (peaks ~1100 nits)
                    let dx = (u - 0.56) * (Double(width) / Double(height))
                    let dy = v - 0.44
                    let d2 = dx * dx + dy * dy
                    let core = exp(-d2 * 180.0)
                    let halo = exp(-d2 * 16.0)
                    let atmosphere = exp(-d2 * 4.5)
                    rNits += 1080.0 * core + 240.0 * halo + 55.0 * atmosphere
                    gNits += 920.0 * core + 150.0 * halo + 38.0 * atmosphere
                    bNits += 620.0 * core + 70.0 * halo + 48.0 * atmosphere

                    // diagonal optical aurora ribbon (ice cyan -> violet)
                    let ribbonD = (v - (0.30 + 0.16 * u + 0.035 * sin(u * 9.0)))
                    let ribbon = exp(-(ribbonD * ribbonD) * 520.0) * (0.4 + 0.6 * sin(u * .pi))
                    rNits += 45.0 * ribbon
                    gNits += 210.0 * ribbon
                    bNits += 360.0 * ribbon
                } else {
                    // dark reflective water plane with perspective horizon grid + specular sun path
                    let depth = max(distH / (1.0 - horizon), 0.002)
                    let persp = 1.0 / (depth + 0.08)
                    let gx = abs(sin((u - 0.5) * persp * 3.8))
                    let gz = abs(sin(persp * 2.4))
                    let grid = (gx > 0.985 || gz > 0.985) ? (0.35 * (1.0 - depth * 0.65)) : 0.0

                    let dx = (u - 0.56) * (1.0 + depth * 1.4)
                    let refl = exp(-(dx * dx) * 95.0) * exp(-depth * 1.8)
                    let ripple = 0.72 + 0.28 * sin(persp * 11.0 + u * 40.0)

                    rNits = 0.8 + 14.0 * (1.0 - depth) + 520.0 * refl * ripple + 42.0 * grid
                    gNits = 1.2 + 22.0 * (1.0 - depth) + 410.0 * refl * ripple + 96.0 * grid
                    bNits = 2.4 + 42.0 * (1.0 - depth) + 320.0 * refl * ripple + 140.0 * grid
                }

                // bottom-left subtle dark ramp bar (0..18 nits) & bottom-right HDR step wedges (100..1000 nits)
                if y >= height - 48 && y < height - 20 && x >= 44 && x < 364 {
                    let t = Double(x - 44) / 320.0
                    let nits = t * t * 32.0
                    rNits = nits; gNits = nits; bNits = nits
                } else if y >= height - 48 && y < height - 20 && x >= width - 364 && x < width - 44 {
                    let stepIndex = (x - (width - 364)) / 64
                    let steps = [100.0, 203.0, 400.0, 700.0, 1000.0]
                    let nits = steps[min(max(stepIndex, 0), steps.count - 1)]
                    rNits = nits; gNits = nits; bNits = nits
                }

                let idx = rowStart + x * 4
                template[idx + 0] = pqByte(bNits)
                template[idx + 1] = pqByte(gNits)
                template[idx + 2] = pqByte(rNits)
                template[idx + 3] = 255
            }
        }
        basePixels = template
    }

    private func emitFrame() {
        let pb = buffers[bufferIndex]
        bufferIndex = (bufferIndex + 1) % buffers.count
        let t = Double(frameCount) / 60.0
        frameCount += 1

        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let count = min(bytesPerRow * height, basePixels.count)
            basePixels.withUnsafeBytes { src in
                _ = memcpy(base, src.baseAddress!, count)
            }

            // stamp a smoothly orbiting 1000-nit HDR specular orb so motion, freeze, fps & latency are visibly live
            let orbX = Int((0.50 + 0.28 * sin(t * 0.65)) * Double(width))
            let orbY = Int((0.36 + 0.08 * cos(t * 1.15)) * Double(height))
            let radius = 44
            let dst = base.assumingMemoryBound(to: UInt8.self)
            let minY = max(orbY - radius, 0)
            let maxY = min(orbY + radius, height - 1)
            let minX = max(orbX - radius, 0)
            let maxX = min(orbX + radius, width - 1)
            let invR2 = 1.0 / Double(radius * radius)

            for y in minY...maxY {
                let dy = Double(y - orbY)
                let row = y * bytesPerRow
                for x in minX...maxX {
                    let dx = Double(x - orbX)
                    let r2 = (dx * dx + dy * dy) * invR2
                    if r2 >= 1.0 { continue }
                    let falloff = exp(-r2 * 4.2)
                    let core = exp(-r2 * 22.0)
                    let addB = pqByte(1150.0 * core + 340.0 * falloff)
                    let addG = pqByte(1050.0 * core + 240.0 * falloff)
                    let addR = pqByte(880.0 * core + 120.0 * falloff)
                    let idx = row + x * 4
                    dst[idx + 0] = max(dst[idx + 0], addB)
                    dst[idx + 1] = max(dst[idx + 1], addG)
                    dst[idx + 2] = max(dst[idx + 2], addR)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let pts = CMTime(value: frameCount, timescale: 60)
        renderer.ingest(CapturedFrame(pixelBuffer: pb, presentationTime: pts, arrivalHostTime: CACurrentMediaTime()))
    }

    @inline(__always)
    private func pqByte(_ nits: Double) -> UInt8 {
        let clamped = min(max(Int(nits.rounded()), 0), 1500)
        return pqLUT[clamped]
    }
}
