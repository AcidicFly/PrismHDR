import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// draws the 1024px master obsidian beam app icon (refractive quartz slab), built in layers like a
// macos 27 icon composer liquid glass icon:
//   0. soft drop shadow + obsidian squircle base (824pt macos icon grid)
//   1. obsidian backdrop (#222630 -> #0f1116 -> #07080b) w/ subtle atmospheric lift + floor caustic
//   2. rear rotated frosted quartz slab (-10 deg) for layered depth
//   3. front luminous quartz slab (+8 deg) w/ contact shadow, frosted specular fill, lensing + bright rim
//   4. diagonal optical beam slicing across the slabs (white core -> #a8d8ff ice cyan exit + caustic glow)
//   5. top glass gloss sheen
//   6. top-left to bottom-right squircle specular rim
// pure coregraphics + imageio on purpose so it runs headless from build-app.sh
//
// usage: AppIconGenerator <output.png>

let canvas = 1024.0

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: AppIconGenerator <output.png>\n".utf8))
    exit(64)
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3),
      let ctx = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
                          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    FileHandle.standardError.write(Data("couldn't make a bitmap context\n".utf8))
    exit(1)
}

@MainActor func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r, g, b, a]) ?? CGColor(gray: 0, alpha: a)
}

@MainActor func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient? {
    CGGradient(colorsSpace: colorSpace, colors: stops.map(\.0) as CFArray, locations: stops.map(\.1))
}

// every layer draws inside its own gstate, so clips + transforms + blend modes never leak out
@MainActor func layer(_ draw: () -> Void) {
    ctx.saveGState()
    draw()
    ctx.restoreGState()
}

@MainActor func radialGlow(_ center: CGPoint, radius: CGFloat, _ r: Double, _ g: Double, _ b: Double, _ a: Double) {
    if let glow = gradient([(color(r, g, b, a), 0), (color(r, g, b, a * 0.35), 0.45), (color(r, g, b, 0), 1)]) {
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
}

// coregraphics is y-up; map the 120x120 obsidian beam spec (112x112 tile at inset 4) cleanly onto the
// 824pt macos squircle grid centred at (512, 512)
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
let svgScale: CGFloat = body.width / 112.0

func svgPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    CGPoint(x: body.minX + (x - 4) * svgScale, y: body.maxY - (y - 4) * svgScale)
}

func cgRadians(svgDegrees: CGFloat) -> CGFloat {
    // svg rotates clockwise in y-down space, cg rotates counter-clockwise in y-up space
    -svgDegrees * .pi / 180.0
}

// --- 0. drop shadow + squircle base ------------------------------------------------------------
layer {
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 34, color: color(0, 0, 0, 0.54))
    ctx.addPath(squircle)
    ctx.setFillColor(color(0.027, 0.031, 0.043))
    ctx.fillPath()
}

ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

// --- 1. obsidian squircle backdrop -------------------------------------------------------------
layer {
    // #222630 -> #0f1116 -> #07080b diagonal obsidian base
    if let bg = gradient([
        (color(0.133, 0.149, 0.188), 0.00),
        (color(0.059, 0.067, 0.086), 0.55),
        (color(0.027, 0.031, 0.043), 1.00),
    ]) {
        ctx.drawLinearGradient(bg, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    }

    // subtle cool optical lift behind the quartz slabs + soft depth vignette in the corners
    radialGlow(svgPoint(52, 46), radius: 520, 0.78, 0.86, 0.98, 0.09)
    if let vignette = gradient([(color(0, 0, 0, 0), 0.55), (color(0, 0, 0, 0.36), 1.0)]) {
        ctx.drawRadialGradient(vignette, startCenter: CGPoint(x: 512, y: 520), startRadius: 0,
                               endCenter: CGPoint(x: 512, y: 520), endRadius: 620, options: [.drawsAfterEndLocation])
    }

    // faint caustic floor spill where the diagonal beam exits towards the lower right
    ctx.setBlendMode(.plusLighter)
    radialGlow(svgPoint(74, 68), radius: 340, 0.66, 0.85, 1.0, 0.14)
}

// --- 2. rear rotated frosted quartz slab (-10 deg) ---------------------------------------------
let rearCenter = svgPoint(55, 65)
let rearRect = CGRect(x: -27 * svgScale, y: -31 * svgScale, width: 54 * svgScale, height: 62 * svgScale)
let rearPath = CGPath(roundedRect: rearRect, cornerWidth: 14 * svgScale, cornerHeight: 14 * svgScale, transform: nil)

layer {
    ctx.translateBy(x: rearCenter.x, y: rearCenter.y)
    ctx.rotate(by: cgRadians(svgDegrees: -10))

    layer {
        ctx.addPath(rearPath)
        ctx.clip()
        if let fill = gradient([
            (color(1.0, 1.0, 1.0, 0.11), 0.0),
            (color(0.84, 0.90, 0.98, 0.06), 0.55),
            (color(1.0, 1.0, 1.0, 0.04), 1.0),
        ]) {
            ctx.drawLinearGradient(fill, start: CGPoint(x: rearRect.minX, y: rearRect.maxY),
                                   end: CGPoint(x: rearRect.maxX, y: rearRect.minY), options: [])
        }
    }

    layer {
        ctx.addPath(rearPath)
        ctx.setLineWidth(6.5)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let rim = gradient([
            (color(1, 1, 1, 0.36), 0.0),
            (color(0.85, 0.91, 1.0, 0.18), 0.55),
            (color(1, 1, 1, 0.24), 1.0),
        ]) {
            ctx.drawLinearGradient(rim, start: CGPoint(x: rearRect.minX, y: rearRect.maxY),
                                   end: CGPoint(x: rearRect.maxX, y: rearRect.minY), options: [])
        }
    }
}

// --- 3. front luminous quartz slab (+8 deg) ----------------------------------------------------
let frontCenter = svgPoint(63, 56)
let frontRect = CGRect(x: -27 * svgScale, y: -32 * svgScale, width: 54 * svgScale, height: 64 * svgScale)
let frontPath = CGPath(roundedRect: frontRect, cornerWidth: 14 * svgScale, cornerHeight: 14 * svgScale, transform: nil)

layer {
    ctx.translateBy(x: frontCenter.x, y: frontCenter.y)
    ctx.rotate(by: cgRadians(svgDegrees: 8))

    // floating contact shadow separating the front quartz plane from the rear slab
    layer {
        ctx.setShadow(offset: CGSize(width: 10, height: -20), blur: 36, color: color(0, 0, 0.02, 0.52))
        ctx.addPath(frontPath)
        ctx.setFillColor(color(0.04, 0.05, 0.08, 0.42))
        ctx.fillPath()
    }

    // frosted luminous quartz fill + internal optical lensing
    layer {
        ctx.addPath(frontPath)
        ctx.clip()
        if let slab = gradient([
            (color(1.0, 1.0, 1.0, 0.62), 0.00),
            (color(0.859, 0.906, 0.969, 0.18), 0.48),
            (color(1.0, 1.0, 1.0, 0.34), 1.00),
        ]) {
            ctx.drawLinearGradient(slab,
                                   start: CGPoint(x: frontRect.minX - 40, y: frontRect.maxY + 20),
                                   end: CGPoint(x: frontRect.maxX + 30, y: frontRect.minY - 30),
                                   options: [])
        }

        // subtle glass thickness bevel just inside the perimeter
        ctx.addPath(frontPath)
        ctx.setStrokeColor(color(0.04, 0.06, 0.12, 0.22))
        ctx.setLineWidth(20)
        ctx.strokePath()

        // additive internal refractive caustic where the beam passes through the slab
        ctx.setBlendMode(.plusLighter)
        radialGlow(CGPoint(x: -10, y: 12), radius: 220, 0.88, 0.94, 1.0, 0.24)
        radialGlow(CGPoint(x: 90, y: -60), radius: 180, 0.66, 0.85, 1.0, 0.18)
    }

    // sharp specular quartz edge (hottest at the top-left catchlight)
    layer {
        ctx.addPath(frontPath)
        ctx.setLineWidth(8.5)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let rim = gradient([
            (color(1, 1, 1, 0.96), 0.00),
            (color(0.88, 0.93, 1.0, 0.56), 0.45),
            (color(0.82, 0.90, 1.0, 0.42), 0.72),
            (color(1, 1, 1, 0.72), 1.00),
        ]) {
            ctx.drawLinearGradient(rim, start: CGPoint(x: frontRect.minX, y: frontRect.maxY),
                                   end: CGPoint(x: frontRect.maxX, y: frontRect.minY), options: [])
        }
    }
}

// --- 4. diagonal optical beam (white core -> ice cyan exit) ------------------------------------
let beamStart = svgPoint(20, 41)
let beamEnd = svgPoint(100, 77)

// soft additive caustic halo around the beam, masked so it tapers smoothly to zero before both tips
layer {
    ctx.setBlendMode(.plusLighter)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setLineCap(.round)
    for step in 0..<14 {
        let width = 104.0 - CGFloat(step) * 6.0
        ctx.setStrokeColor(color(0.76, 0.90, 1.0, 0.042))
        ctx.setLineWidth(width)
        ctx.move(to: beamStart)
        ctx.addLine(to: beamEnd)
        ctx.strokePath()
    }
    ctx.setBlendMode(.destinationIn)
    if let mask = gradient([
        (color(1, 1, 1, 0.0), 0.06),
        (color(1, 1, 1, 0.95), 0.48),
        (color(1, 1, 1, 0.70), 0.72),
        (color(1, 1, 1, 0.0), 0.94),
    ]) {
        ctx.drawLinearGradient(mask, start: beamStart, end: beamEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    ctx.endTransparencyLayer()
}

// crisp luminous beam core, feathering cleanly to zero at entry + exit
layer {
    ctx.setBlendMode(.plusLighter)
    ctx.setLineCap(.round)
    ctx.move(to: beamStart)
    ctx.addLine(to: beamEnd)
    ctx.setLineWidth(17.5)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let core = gradient([
        (color(1.0, 1.0, 1.0, 0.0), 0.04),
        (color(1.0, 1.0, 1.0, 0.96), 0.48),
        (color(0.659, 0.847, 1.0, 0.76), 0.74),
        (color(0.659, 0.847, 1.0, 0.0), 0.96),
    ]) {
        ctx.drawLinearGradient(core, start: beamStart, end: beamEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}

// subtle bright refraction glint where the beam pierces the front slab center
layer {
    ctx.setBlendMode(.plusLighter)
    radialGlow(svgPoint(58, 58), radius: 74, 1.0, 1.0, 1.0, 0.34)
}

// --- 5. top glass gloss sheen ------------------------------------------------------------------
layer {
    let glossRect = CGRect(x: body.minX, y: body.midY + 14, width: body.width, height: body.height / 2 - 14)
    let glossPath = CGPath(roundedRect: glossRect, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.addPath(glossPath)
    ctx.clip()
    if let gloss = gradient([
        (color(1, 1, 1, 0.25), 0.00),
        (color(1, 1, 1, 0.04), 0.45),
        (color(1, 1, 1, 0.0), 1.00),
    ]) {
        ctx.drawLinearGradient(gloss, start: CGPoint(x: body.midX, y: body.maxY),
                               end: CGPoint(x: body.midX, y: glossRect.minY), options: [])
    }
}

// --- 6. squircle specular rim ------------------------------------------------------------------
layer {
    let rimRect = body.insetBy(dx: 3, dy: 3)
    ctx.addPath(CGPath(roundedRect: rimRect, cornerWidth: 182, cornerHeight: 182, transform: nil))
    ctx.setLineWidth(6.5)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let rim = gradient([
        (color(1, 1, 1, 0.78), 0.00),
        (color(1, 1, 1, 0.18), 0.35),
        (color(1, 1, 1, 0.06), 0.72),
        (color(1, 1, 1, 0.34), 1.00),
    ]) {
        ctx.drawLinearGradient(rim, start: CGPoint(x: body.minX, y: body.maxY),
                               end: CGPoint(x: body.maxX, y: body.minY), options: [])
    }
}

ctx.restoreGState()

guard let image = ctx.makeImage(),
      let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("couldn't encode the icon png\n".utf8))
    exit(1)
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else {
    FileHandle.standardError.write(Data("couldn't write \(outputURL.path)\n".utf8))
    exit(1)
}
