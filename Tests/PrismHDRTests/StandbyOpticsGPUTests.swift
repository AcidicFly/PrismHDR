import Foundation
import Metal
@testable import PrismHDRCore
import simd
import Testing

// runs the real StandbyOptics.metal (the swiftui .colorEffect standby backdrop) on the gpu over a full
// 1280x800 window. swiftpm can't see the swiftui metal header, so the source gets its include stripped +
// a tiny probe kernel appended that calls the (de-stitchabled) entry point per pixel, exactly the args swiftui
// passes. compiled w/ the default (fast) math mode, same as build-app.sh's offline metallib, because
// that's where tanh / pow blew up into nan

private let opticsURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../../Sources/PrismHDR/Shaders/StandbyOptics.metal")
    .standardizedFileURL

private let probeKernel = """

struct StandbyProbeArgs {
    float2 size;
    float t;
    float scale;
    float4 textR;
    float4 dockR;
    float4 pillR;
    float2 emblem;
    float iris;
};

kernel void standbyOpticsProbe(texture2d<float, access::write> out [[texture(0)]],
                               constant StandbyProbeArgs &a [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    float2 pos = float2(gid) + 0.5;
    half4 c = standbyOptics(pos, half4(0.0h), a.size, a.t, a.scale, a.textR, a.dockR, a.pillR, a.emblem, a.iris);
    out.write(float4(c), gid);
}
"""

// mirrors StandbyProbeArgs (float4 members land on 16 byte boundaries in both)
private struct StandbyProbeArgs {
    var size: SIMD2<Float>
    var t: Float
    var scale: Float
    var textR: SIMD4<Float>
    var dockR: SIMD4<Float>
    var pillR: SIMD4<Float>
    var emblem: SIMD2<Float>
    var iris: Float = 0
}

private enum StandbyProbeError: Error {
    case setup(String)
}

private final class StandbyProbe {
    static let width = 1280
    static let height = 800

    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw StandbyProbeError.setup("no metal device") }
        let source = try String(contentsOf: opticsURL, encoding: .utf8)
            .replacingOccurrences(of: "#include <SwiftUI/SwiftUI_Metal.h>", with: "")
            // a plain function call from the probe, a stitchable (visible) one would need a linked function table
            .replacingOccurrences(of: "[[ stitchable ]]", with: "")
        let options = MTLCompileOptions()
        options.mathMode = .fast
        let library = try device.makeLibrary(source: source + probeKernel, options: options)
        guard let function = library.makeFunction(name: "standbyOpticsProbe") else {
            throw StandbyProbeError.setup("probe kernel missing")
        }
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)
    }

    // the copy block's rect, shared w/ the contrast test so it checks exactly what the velvet sits under
    static let textRect = SIMD4<Float>(470, 386, 340, 66)

    // a 1280x800 standby window: emblem at the column's resting spot, copy under it, dock along the bottom,
    // edr pill top right, all in points like the real onGeometryChange rects
    // shared w/ the iris test so it can find the aperture rim
    static let emblem = SIMD2<Float>(640, 296)

    func render(t: Float, iris: Float = 0) throws -> [SIMD4<Float>] {
        let w = Self.width, h = Self.height
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        descriptor.usage = .shaderWrite
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StandbyProbeError.setup("no target") }
        var args = StandbyProbeArgs(size: SIMD2(Float(w), Float(h)), t: t, scale: 1,
                                    textR: Self.textRect,
                                    dockR: SIMD4(420, 738, 440, 40),
                                    pillR: SIMD4(1110, 10, 150, 28),
                                    emblem: Self.emblem,
                                    iris: iris)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBytes(&args, length: MemoryLayout<StandbyProbeArgs>.stride, index: 0)
        let tw = pipeline.threadExecutionWidth
        let th = max(min(pipeline.maxTotalThreadsPerThreadgroup / tw, 16), 1)
        encoder.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * MemoryLayout<SIMD4<Float>>.stride,
                             from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return pixels
    }
}

private let hasGPU = MTLCreateSystemDefaultDevice() != nil

// wcag 2.x relative luminance of an srgb encoded color
private func relativeLuminance(_ r: Float, _ g: Float, _ b: Float) -> Float {
    func linear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : Float(pow(Double((c + 0.055) / 1.055), 2.4))
    }
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
}

// largest per channel difference between two pixels
private func delta(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
    let d = a - b
    return max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w)))
}

// the probe window's portal state at iris p + clock t, straight from the shared swift mirror of the shader
// field (LiquidPortalMath.portalEval), so a test walks the exact organic contour the gpu draws
private func portalFrame(iris: Float, t: Float) -> LiquidPortalMath.Frame {
    LiquidPortalMath.frame(iris: Double(iris), t: Double(t), width: Double(StandbyProbe.width),
                           height: Double(StandbyProbe.height),
                           emblem: SIMD2(Double(StandbyProbe.emblem.x), Double(StandbyProbe.emblem.y)))
}

// bilinear read of a rendered frame at a point (pt == px in the probe), nil off frame
private func bilinear(_ pixels: [SIMD4<Float>], _ q: SIMD2<Double>) -> SIMD4<Float>? {
    let w = StandbyProbe.width, h = StandbyProbe.height
    // pixel centres sit at +0.5
    let x = q.x - 0.5, y = q.y - 0.5
    guard x >= 0, y >= 0, x < Double(w - 1), y < Double(h - 1) else { return nil }
    let x0 = Int(x), y0 = Int(y)
    let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
    let a = pixels[y0 * w + x0], b = pixels[y0 * w + x0 + 1]
    let c = pixels[(y0 + 1) * w + x0], d = pixels[(y0 + 1) * w + x0 + 1]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
}

@Suite("gpu standby optics (StandbyOptics.metal)", .enabled(if: hasGPU, "needs a metal device"), .serialized)
struct StandbyOpticsGPUTests {
    private let probe: StandbyProbe

    init() throws {
        probe = try StandbyProbe()
    }

    // the obsidian base after the vignette never drops under ~0.012 (blue ~0.017) anywhere, so any pixel
    // darker than that is a nan / inf hole the final max(col, 0) flattened to pure black
    @Test("every pixel is finite, in range + never falls through the obsidian floor (no black void)",
          arguments: [Float(0), 37.3, 137, 211.7, 299.9, 450.5, 523.25, 599.99])
    func noNaNOrVoid(t: Float) throws {
        let pixels = try probe.render(t: t)
        var nonFinite = 0, void = 0, overRange = 0, translucent = 0
        for p in pixels {
            if !(p.x.isFinite && p.y.isFinite && p.z.isFinite && p.w.isFinite) { nonFinite += 1; continue }
            if p.z < 0.008 { void += 1 }
            if max(p.x, max(p.y, p.z)) > 1.0 { overRange += 1 }
            // iris 0 is the exact at rest path: fully opaque everywhere
            if p.w != 1 { translucent += 1 }
        }
        #expect(nonFinite == 0, "t=\(t): \(nonFinite) nan/inf pixels")
        #expect(void == 0, "t=\(t): \(void) pixels fell through to black")
        #expect(overRange == 0, "t=\(t): \(overRange) pixels over 1.0")
        #expect(translucent == 0, "t=\(t): \(translucent) pixels not fully opaque at iris 0")
    }

    // no hard seams: the brightest 1 px step anywhere stays far below what a cut-off edge produces
    @Test("smooth everywhere: no hard edges or seams across the frame", arguments: [Float(12.5), 305])
    func smooth(t: Float) throws {
        let pixels = try probe.render(t: t)
        let w = StandbyProbe.width, h = StandbyProbe.height
        var worst: Float = 0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let p = pixels[y * w + x]
                let dx = delta(pixels[y * w + x + 1], p)
                let dy = delta(pixels[(y + 1) * w + x], p)
                worst = max(worst, max(dx, dy))
            }
        }
        #expect(worst < 0.12, "max 1px step \(worst)")
    }

    // every phase is a whole number of cycles per 600s, so the timeline's wrap back to 0 can't jump
    @Test("600s wrap is seamless")
    func seamlessWrap() throws {
        let end = try probe.render(t: 599.995)
        let start = try probe.render(t: 0)
        let worst = zip(end, start).map { delta($0, $1) }.max() ?? 0
        #expect(worst < 0.01, "wrap jump \(worst)")
    }

    // the backdrop has to read as alive: a quarter second of motion visibly moves light around
    @Test("visibly animated: 0.25s apart frames differ", arguments: [Float(40), 333])
    func alive(t: Float) throws {
        let a = try probe.render(t: t)
        let b = try probe.render(t: t + 0.25)
        var changed = 0
        for (p, q) in zip(a, b) where delta(p, q) > 2.0 / 255.0 {
            changed += 1
        }
        let fraction = Double(changed) / Double(a.count)
        #expect(fraction > 0.02, "only \(fraction * 100)% of pixels moved in 0.25s")
    }

    // the detail copy is white at 74% opacity (AmbientIdleView), composited over whatever the backdrop
    // draws under it. at the refraction pulse crossings the hero curtain flares right through the column,
    // so every pixel of the copy block has to keep wcag aa (4.5:1) against its own composite
    @Test("detail copy keeps wcag aa 4.5:1 over the velvet at pulse crossings", arguments: [Float(5), 135, 305])
    func copyContrast(t: Float) throws {
        let pixels = try probe.render(t: t)
        let w = StandbyProbe.width
        let r = StandbyProbe.textRect
        let alpha: Float = 0.74
        var worst = Float.infinity
        for y in Int(r.y)..<Int(r.y + r.w) {
            for x in Int(r.x)..<Int(r.x + r.z) {
                let bg = pixels[y * w + x]
                let ink = SIMD3<Float>(repeating: alpha) + (1 - alpha) * SIMD3(bg.x, bg.y, bg.z)
                let lText = relativeLuminance(ink.x, ink.y, ink.z)
                let lBack = relativeLuminance(bg.x, bg.y, bg.z)
                worst = min(worst, (max(lText, lBack) + 0.05) / (min(lText, lBack) + 0.05))
            }
        }
        #expect(worst >= 4.5, "t=\(t): worst copy contrast \(worst):1")
    }

    // mid sweep the aperture is a real hole (live video shows thru the emblem) + the corners are still the
    // darkroom
    @Test("iris mid sweep: finite, premultiplied, open centre + opaque corners", arguments: [Float(0), 137])
    func irisAperture(t: Float) throws {
        let iris: Float = 0.45
        let pixels = try probe.render(t: t, iris: iris)
        let w = StandbyProbe.width, h = StandbyProbe.height
        let e = StandbyProbe.emblem

        var nonFinite = 0, overRange = 0, unpremultiplied = 0
        for p in pixels {
            if !(p.x.isFinite && p.y.isFinite && p.z.isFinite && p.w.isFinite) { nonFinite += 1; continue }
            if max(p.x, max(p.y, p.z)) > 1.0 || p.w > 1.0 || p.w < 0 { overRange += 1 }
            // premultiplied output: no channel may exceed alpha
            if max(p.x, max(p.y, p.z)) > p.w + 1.0 / 255.0 { unpremultiplied += 1 }
        }
        #expect(nonFinite == 0, "\(nonFinite) nan/inf pixels at iris \(iris)")
        #expect(overRange == 0, "\(overRange) pixels out of range at iris \(iris)")
        #expect(unpremultiplied == 0, "\(unpremultiplied) pixels brighter than their alpha")

        func pixel(_ x: Float, _ y: Float) -> SIMD4<Float> {
            let xi = min(max(Int(x), 0), w - 1), yi = min(max(Int(y), 0), h - 1)
            return pixels[yi * w + xi]
        }

        // a 40 pt disc around the emblem is fully open
        var worstCentre: Float = 0
        for dy in stride(from: Float(-40), through: 40, by: 4) {
            for dx in stride(from: Float(-40), through: 40, by: 4) where dx * dx + dy * dy <= 1600 {
                worstCentre = max(worstCentre, pixel(e.x + dx, e.y + dy).w)
            }
        }
        #expect(worstCentre < 0.02, "centre alpha \(worstCentre)")

        // every window corner is still solid darkroom
        let worstCorner = [pixel(1, 1), pixel(Float(w) - 2, 1), pixel(1, Float(h) - 2), pixel(Float(w) - 2, Float(h) - 2)]
            .map(\.w).min() ?? 0
        #expect(worstCorner > 0.98, "corner alpha \(worstCorner)")
    }

    // the whole sweep, both ways: every pixel finite, in range + strictly premultiplied, never a black void
    // in the darkroom that's left, at the extremes of the clock too
    @Test("portal sweep: finite, in range + premultiplied at every iris step",
          arguments: [Float(0), 211.7, 599.99])
    func portalSweepFinite(t: Float) throws {
        for iris: Float in [0.0002, 0.01, 0.05, 0.15, 0.3, 0.5, 0.7, 0.85, 0.95, 0.99, 0.9998] {
            let pixels = try probe.render(t: t, iris: iris)
            var nonFinite = 0, overRange = 0, unpremultiplied = 0
            for p in pixels {
                if !(p.x.isFinite && p.y.isFinite && p.z.isFinite && p.w.isFinite) { nonFinite += 1; continue }
                if max(p.x, max(p.y, p.z)) > 1.0 || min(p.x, min(p.y, p.z)) < 0 || p.w > 1.0 || p.w < 0 { overRange += 1 }
                if max(p.x, max(p.y, p.z)) > p.w + 1.0 / 255.0 { unpremultiplied += 1 }
            }
            #expect(nonFinite == 0, "t=\(t) iris=\(iris): \(nonFinite) nan/inf pixels")
            #expect(overRange == 0, "t=\(t) iris=\(iris): \(overRange) pixels out of range")
            #expect(unpremultiplied == 0, "t=\(t) iris=\(iris): \(unpremultiplied) pixels brighter than their alpha")
        }
    }

    // at (and a hair under) iris 1 the backdrop is exactly nothing: the live picture shows untouched, no
    // lip, no leftover water, so the standby layer can unmount w/o a pop
    @Test("portal fully open is exactly transparent", arguments: [Float(0), 137, 599.99])
    func portalFullyOpenIsEmpty(t: Float) throws {
        for iris: Float in [0.99995, 1.0] {
            let pixels = try probe.render(t: t, iris: iris)
            let lit = pixels.filter { $0 != .zero }.count
            #expect(lit == 0, "t=\(t) iris=\(iris): \(lit) pixels not fully transparent")
        }
    }

    // the front is organic, never a circle: the alpha = 0.5 parting (walked on the gpu frame along 180 rays)
    // sits >= 45 pt nearer / farther from the emblem depending on direction, and the water side carries no
    // concentric rings at all: everywhere the shared field says phi < -24 pt, this layer is empty
    @Test("organic non circular wavefront, nothing drawn on the water side", arguments: [Float(0), 137, 433.3])
    func organicNonCircularWavefront(t: Float) throws {
        let iris: Float = 0.5
        let pixels = try probe.render(t: t, iris: iris)
        let e = SIMD2<Double>(Double(StandbyProbe.emblem.x), Double(StandbyProbe.emblem.y))

        var radii: [Double] = []
        for i in 0..<180 {
            let angle = Double(i) / 180 * 2 * .pi
            let dir = SIMD2(cos(angle), sin(angle))
            var previous: (s: Double, a: Float)?
            var s = 0.0
            while let p = bilinear(pixels, e + dir * s) {
                if let prev = previous, prev.a < 0.5, p.w >= 0.5 {
                    radii.append(prev.s + (s - prev.s) * Double((0.5 - prev.a) / max(p.w - prev.a, 1e-6)))
                    break
                }
                previous = (s, p.w)
                s += 0.5
            }
        }
        #expect(radii.count >= 60, "only \(radii.count) rays found the parting in frame")
        let spread = (radii.max() ?? 0) - (radii.min() ?? 0)
        #expect(spread >= 45, "t=\(t): the parting is too round, radius only varies by \(spread) pt")

        // the gpu parting really is the shared field's phi = 0 contour (the swift mirror of the field both
        // shaders evaluate): alpha 0.5 lands within 6 pt of it on (all but the odd specular glint's) rays
        let f = portalFrame(iris: iris, t: t)
        var agree = 0, checked = 0
        for i in 0..<72 {
            let angle = Double(i) / 72 * 2 * .pi
            let dir = SIMD2(cos(angle), sin(angle))
            guard let s0 = LiquidPortalMath.contourDistance(direction: dir, in: f),
                  let inside = bilinear(pixels, e + dir * (s0 - 6)), let outside = bilinear(pixels, e + dir * (s0 + 6)) else { continue }
            checked += 1
            if inside.w < 0.5 && outside.w > 0.5 { agree += 1 }
        }
        #expect(checked >= 24, "only \(checked) contour checks in frame")
        #expect(Double(agree) >= 0.9 * Double(checked), "alpha 0.5 strays from the phi = 0 contour: \(agree) / \(checked) rays agree")

        // no rings behind the front: every pixel with phi < -24 is (all but) empty
        let w = StandbyProbe.width, h = StandbyProbe.height
        var ringPixels = 0, waterPixels = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) {
                let phi = LiquidPortalMath.phi(at: SIMD2(Double(x) + 0.5, Double(y) + 0.5), in: f)
                guard phi < -24 else { continue }
                waterPixels += 1
                if pixels[y * w + x].w >= 0.01 { ringPixels += 1 }
            }
        }
        #expect(waterPixels > 20_000, "the water is too small to judge: \(waterPixels) samples")
        #expect(ringPixels == 0, "t=\(t): \(ringPixels) water side pixels still carry darkroom light")
    }

    // the darkroom side lip is lit like a real wet meniscus: walked along the organic contour, the dual
    // softbox reflections throw a bright specular where the curved lip faces a light (and much less where it
    // doesn't, so it never reads as an evenly glowing ring), w/ a subtle prismatic lip: red leads just
    // outside the front, blue trails just inside
    @Test("meniscus: lit specular + subtle chromatic lip along the organic contour", arguments: [Float(0), 137, 433.3])
    func meniscusSpecularAndDispersion(t: Float) throws {
        let iris: Float = 0.45
        let pixels = try probe.render(t: t, iris: iris)
        let f = portalFrame(iris: iris, t: t)
        let e = f.emblem

        var redLead: Float = 0, blueTrail: Float = 0, leadSamples = 0
        var peaks: [Float] = []
        for i in 0..<240 {
            let angle = Double(i) / 240 * 2 * .pi
            let dir = SIMD2(cos(angle), sin(angle))
            // the brightest point across the lip on this ray
            var peak: Float = 0
            for level in stride(from: -10.0, through: 30.0, by: 2.0) {
                guard let s = LiquidPortalMath.contourDistance(direction: dir, level: level, in: f),
                      let p = bilinear(pixels, e + dir * s) else { continue }
                peak = max(peak, max(p.x, max(p.y, p.z)))
            }
            if peak > 0 { peaks.append(peak) }
            guard let sOut = LiquidPortalMath.contourDistance(direction: dir, level: 5, in: f),
                  let sIn = LiquidPortalMath.contourDistance(direction: dir, level: -5, in: f),
                  let outside = bilinear(pixels, e + dir * sOut), let inside = bilinear(pixels, e + dir * sIn) else { continue }
            leadSamples += 1
            redLead += outside.x - outside.z
            blueTrail += inside.z - inside.x
        }
        #expect(peaks.count >= 60, "only \(peaks.count) lip walks landed in frame")
        let brightest = peaks.max() ?? 0
        let median = peaks.sorted()[peaks.count / 2]
        #expect(brightest > 0.35, "t=\(t): no bright specular on the lip (max \(brightest))")
        #expect(brightest > 2.2 * median, "t=\(t): the lip glows evenly like a ring (max \(brightest), median \(median))")

        #expect(leadSamples >= 40, "only \(leadSamples) dispersion samples in frame")
        let n = Float(max(leadSamples, 1))
        #expect(redLead / n > 0.015, "t=\(t): no red lead outside the front: \(redLead / n)")
        #expect(blueTrail / n > 0.015, "t=\(t): no blue trail inside the front: \(blueTrail / n)")
    }

    // the portal is liquid, never a hard cut: no 1 px step anywhere comes close to a cut off edge (a hard
    // aperture steps >= 0.5), at a few points in the sweep. the brightest steps are the key softbox's
    // specular core on the lit flank of the lip
    @Test("portal smooth: no hard edges anywhere mid sweep", arguments: [Float(0.2), 0.5, 0.8])
    func portalSmooth(iris: Float) throws {
        let pixels = try probe.render(t: 137, iris: iris)
        let w = StandbyProbe.width, h = StandbyProbe.height
        var worst: Float = 0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let p = pixels[y * w + x]
                let dx = delta(pixels[y * w + x + 1], p)
                let dy = delta(pixels[(y + 1) * w + x], p)
                worst = max(worst, max(dx, dy))
            }
        }
        #expect(worst < 0.2, "iris \(iris): max 1px step \(worst)")
    }
}
