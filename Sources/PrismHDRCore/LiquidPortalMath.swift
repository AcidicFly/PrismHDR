import Foundation

// the standby <-> live liquid portal, shared by the app + the gpu tests:
//   LiquidPortalTrack     one deterministic, frame locked sweep. the swiftui darkroom (TimelineView ->
//                         StandbyOptics.metal) and the metal live renderer (display link -> HDRShaders.metal)
//                         each sample it at their own frame time, so both halves of the water surface move
//                         as one without any animation state crossing threads
//   LiquidPortalMath      cpu mirror of the shared shader field (portalEval + cornerDistance in both .metal
//                         files), so StandbyOpticsGPUTests can walk the exact organic phi = 0 contour
//
// every time phase is a whole number of cycles per 600s (the shaders' WRAP), so the clock wrapping back to 0
// is seamless. no atan2, no pow anywhere in the field

// MARK: - frame track

// what one frame of the portal looks like
public struct PortalFrameSample: Sendable, Equatable {
    // 0 = closed darkroom, 1 = fully open live picture
    public var iris: Double
    // 0 live, 1 standby: the picture surfaces from (+ sinks back into) a soft dim behind the front
    public var dim: Double
    // shader clock, wrapped into 0..<600 s
    public var t: Double
    // the water surface is on screen this frame (mid sweep, motion allowed)
    public var isActive: Bool

    public init(iris: Double, dim: Double, t: Double, isActive: Bool) {
        self.iris = iris
        self.dim = dim
        self.t = t
        self.isActive = isActive
    }
}

public struct LiquidPortalTrack: Sendable, Equatable {
    // Date.timeIntervalSinceReferenceDate the sweep starts at
    public var startRefTime: Double
    public var duration: Double
    public var fromIris: Double
    public var targetIris: Double
    public var fromDim: Double
    public var targetDim: Double
    // standby -> live (open curve) vs live -> standby (close curve)
    public var opening: Bool
    // the window (pt), the emblem the portal opens from (pt, window space) + the backing scale
    public var windowWidth: Double
    public var windowHeight: Double
    public var emblemX: Double
    public var emblemY: Double
    public var backingScale: Double
    // Date.timeIntervalSinceReferenceDate - CACurrentMediaTime() when the track was made: the display link's
    // host time + this == the reference clock the swiftui side samples with
    public var clockOffset: Double
    public var reduceMotion: Bool

    public static let openDuration = 1.05
    public static let closeDuration = 0.88
    // cubic-bezier control points (css style x1, y1, x2, y2)
    public static let openCurve = (x1: 0.22, y1: 0.0, x2: 0.14, y2: 1.0)
    public static let closeCurve = (x1: 0.42, y1: 0.0, x2: 0.22, y2: 1.0)

    public init(startRefTime: Double, duration: Double, fromIris: Double, targetIris: Double,
                fromDim: Double, targetDim: Double, opening: Bool,
                windowWidth: Double, windowHeight: Double, emblemX: Double, emblemY: Double,
                backingScale: Double, clockOffset: Double, reduceMotion: Bool) {
        self.startRefTime = startRefTime
        self.duration = duration
        self.fromIris = fromIris
        self.targetIris = targetIris
        self.fromDim = fromDim
        self.targetDim = targetDim
        self.opening = opening
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.emblemX = emblemX
        self.emblemY = emblemY
        self.backingScale = backingScale
        self.clockOffset = clockOffset
        self.reduceMotion = reduceMotion
    }

    // at rest: darkroom closed over the window / picture fully open. no geometry yet (0 = unknown)
    public static let settledStandby = LiquidPortalTrack(startRefTime: 0, duration: 0, fromIris: 0, targetIris: 0,
                                                         fromDim: 1, targetDim: 1, opening: false,
                                                         windowWidth: 0, windowHeight: 0, emblemX: 0, emblemY: 0,
                                                         backingScale: 2, clockOffset: 0, reduceMotion: false)
    public static let settledLive = LiquidPortalTrack(startRefTime: 0, duration: 0, fromIris: 1, targetIris: 1,
                                                      fromDim: 0, targetDim: 0, opening: true,
                                                      windowWidth: 0, windowHeight: 0, emblemX: 0, emblemY: 0,
                                                      backingScale: 2, clockOffset: 0, reduceMotion: false)

    // 0...1 eased progress of the sweep at refTime
    public func progress(atRefTime refTime: Double) -> Double {
        guard duration > 0, refTime.isFinite else { return 1 }
        let x = min(max((refTime - startRefTime) / duration, 0), 1)
        let c = opening ? Self.openCurve : Self.closeCurve
        return Self.cubicBezier(x1: c.x1, y1: c.y1, x2: c.x2, y2: c.y2, x: x)
    }

    public func sample(atRefTime refTime: Double) -> PortalFrameSample {
        let eased = progress(atRefTime: refTime)
        let iris = min(max(fromIris + (targetIris - fromIris) * eased, 0), 1)
        let dim = min(max(fromDim + (targetDim - fromDim) * eased, 0), 1)
        let wrapped = refTime.isFinite ? refTime.truncatingRemainder(dividingBy: 600) : 0
        let t = (wrapped + 600).truncatingRemainder(dividingBy: 600)
        return PortalFrameSample(iris: iris, dim: dim, t: t,
                                 isActive: !reduceMotion && iris > 0.0001 && iris < 0.9999)
    }

    // when the sweep is over (reference clock)
    public var endRefTime: Double { startRefTime + max(duration, 0) }

    // css cubic-bezier(x1, y1, 0... ) easing: solve x(s) = x for the curve parameter w/ 6 newton-raphson
    // steps (+ a bisection safety net if the slope ever flattens), then return y(s)
    public static func cubicBezier(x1: Double, y1: Double, x2: Double, y2: Double, x: Double) -> Double {
        if !(x > 0) { return 0 }
        if x >= 1 { return 1 }
        func curve(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
        }
        func slope(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * a + 6 * u * s * (b - a) + 3 * s * s * (1 - b)
        }
        var s = x
        for _ in 0..<6 {
            let error = curve(s, x1, x2) - x
            let d = slope(s, x1, x2)
            guard abs(d) > 1e-9 else { break }
            s = min(max(s - error / d, 0), 1)
        }
        if abs(curve(s, x1, x2) - x) > 1e-7 {
            var lo = 0.0, hi = 1.0
            for _ in 0..<40 {
                s = (lo + hi) / 2
                if curve(s, x1, x2) < x { lo = s } else { hi = s }
            }
        }
        return curve(s, y1, y2)
    }
}

// MARK: - shared field (cpu mirror of the shaders)

public enum LiquidPortalMath {
    public static let wrap = 600.0
    // R = p * (corner + reach) - inset: at p 1 the front (+ its 14 pt feather) has cleared the farthest
    // corner even w/ the organic lobes, at p 0 it sits 32 pt inside the emblem (nothing open)
    public static let reach = 96.0
    public static let inset = 32.0
    // the hero beam axis (23 deg, y down) + its perpendicular
    public static let axis = SIMD2<Double>(0.92050485, 0.39073113)
    public static let perp = SIMD2<Double>(-0.39073113, 0.92050485)

    // 0 at rest (closed or open), 1 mid sweep
    public static func envelope(_ p: Double) -> Double {
        max(sin(.pi * min(max(p, 0), 1)), 0)
    }

    public static func baseRadius(p: Double, corner: Double) -> Double {
        p * (corner + reach) - inset
    }

    // farthest window corner from the emblem (pt), the same max the shaders take
    public static func cornerDistance(emblemX: Double, emblemY: Double, width: Double, height: Double) -> Double {
        max(max(hypot(emblemX, emblemY), hypot(width - emblemX, emblemY)),
            max(hypot(emblemX, height - emblemY), hypot(width - emblemX, height - emblemY)))
    }

    static func fract(_ x: Double) -> Double { x - floor(x) }

    public static func cyclePhase(_ cycles: Double, _ t: Double) -> Double {
        2 * .pi * fract(cycles * t / wrap)
    }

    public static func gauss(_ x: Double) -> Double { exp(-min(x * x, 64)) }

    // portalFluidFlow: a 2d c-infinity domain warped flow. its jacobian is bounded by 2.42 (per unit of q),
    // so the 0.085 * minDim displacement over q = rel / (0.28 * minDim) has a lipschitz constant <= 0.735,
    // under the 0.925 the anisotropic shaping keeps: the warp is a diffeomorphism, no folds, no islands
    public static func fluidFlow(_ q: SIMD2<Double>, tw: Double) -> SIMD2<Double> {
        let p1 = cyclePhase(270, tw), p2 = cyclePhase(330, tw), p3 = cyclePhase(390, tw)
        let w = q + 0.25 * SIMD2(sin(1.7 * q.y + p1), sin(1.5 * q.x - p2))
        return SIMD2(0.50 * sin(1.1 * w.y + 0.6 * w.x + p2 + 0.7) + 0.25 * sin(1.9 * w.y - 1.3 * w.x - p3 + 2.1),
                     0.50 * sin(1.2 * w.x - 0.5 * w.y - p1 + 1.9) + 0.25 * sin(1.7 * w.x + 1.4 * w.y + p3 + 4.0))
    }

    public struct Field: Sendable, Equatable {
        // organic signed distance to the wavefront (pt): > 0 out in the darkroom, < 0 in the water
        public var phi: Double
        // broad screen space sheet swell 0...1
        public var swell: Double
        // capillary dimples -1...1
        public var cap: Double
    }

    // mirrors portalEval(pos, emblem, tw, env, R, minDim) in both shaders
    public static func portalEval(pos: SIMD2<Double>, emblem: SIMD2<Double>, tw: Double, env: Double,
                                  R: Double, minDim: Double) -> Field {
        let rel = pos - emblem
        let k = 0.75 * env
        let along = (rel * axis).sum() * (1 + (0.90 - 1) * k)
        let across = (rel * perp).sum() * (1 + (1.10 - 1) * k)
        let shaped = axis * along + perp * across
        let qMacro = rel / (minDim * 0.28)
        let flow = fluidFlow(qMacro, tw: tw)
        let warped = shaped + flow * (env * 0.085 * minDim)
        let dWarped = sqrt((warped * warped).sum() + 4) - 2
        let lobe = sin((qMacro * SIMD2(1.3, -0.8)).sum() + cyclePhase(210, tw) + 0.4)
                 * cos((qMacro * SIMD2(0.7, 1.1)).sum() - cyclePhase(150, tw) + 1.3)
        let phi = dWarped + env * 0.026 * minDim * lobe - R

        let qs = rel / (minDim * 0.06)
        let s1 = sin((qs * SIMD2(0.82, 0.31)).sum() - cyclePhase(420, tw))
        let s2 = sin((qs * SIMD2(-0.36, 0.88)).sum() - cyclePhase(480, tw) + 1.7)
        let s3 = sin((qs * SIMD2(0.58, -0.66)).sum() + cyclePhase(540, tw) + 3.1)
        let swell = 0.5 + (s1 + 0.8 * s2 + 0.6 * s3) / 4.8

        let qc = rel / (minDim * 0.018) + 1.6 * flow
        let c1 = sin((qc * SIMD2(0.93, 0.37)).sum() - cyclePhase(900, tw))
        let c2 = sin((qc * SIMD2(-0.41, 0.89)).sum() + cyclePhase(780, tw) + 0.9)
        let c3 = sin((qc * SIMD2(0.71, -1.14)).sum() + cyclePhase(660, tw) + 2.3)
        let cap = (c1 + 0.8 * c2 + 0.6 * c3) / 2.4 * gauss(max(-phi, 0) / 150)
        return Field(phi: phi, swell: swell, cap: cap)
    }

    // mirrors portalHeight: the raised meniscus lens + one calming wake behind it
    public static func height(_ f: Field, env: Double) -> Double {
        let meniscus = (0.72 * gauss((f.phi + 8) / 24) + 0.52 * gauss((f.phi + 44) / 56)) * (0.85 + 0.30 * f.swell)
        let behind = max(-f.phi, 0)
        let t = min(max((f.phi + 28) / 42, 0), 1)
        let wakeGate = 1 - t * t * (3 - 2 * t)
        let wake = wakeGate * exp(-min(behind / 210, 16)) * (0.34 * f.swell + 0.14 * f.cap)
        return env * (meniscus + wake)
    }

    // the whole portal state for one window at iris p + clock t
    public struct Frame: Sendable, Equatable {
        public var env: Double
        public var R: Double
        public var minDim: Double
        public var tw: Double
        public var emblem: SIMD2<Double>
    }

    public static func frame(iris: Double, t: Double, width: Double, height: Double, emblem: SIMD2<Double>) -> Frame {
        let p = min(max(iris, 0), 1)
        let corner = cornerDistance(emblemX: emblem.x, emblemY: emblem.y, width: width, height: height)
        let tw = fract(max(t, 0) / wrap) * wrap
        return Frame(env: envelope(p), R: baseRadius(p: p, corner: corner), minDim: max(min(width, height), 1),
                     tw: tw, emblem: emblem)
    }

    public static func phi(at pos: SIMD2<Double>, in f: Frame) -> Double {
        portalEval(pos: pos, emblem: f.emblem, tw: f.tw, env: f.env, R: f.R, minDim: f.minDim).phi
    }

    // walks the ray emblem + s * dir outward + returns the first s where phi crosses `level` (bisected to
    // 0.01 pt), nil if it never does within maxDistance
    public static func contourDistance(direction dir: SIMD2<Double>, level: Double = 0, in f: Frame,
                                       maxDistance: Double = 4000) -> Double? {
        let step = 2.0
        guard phi(at: f.emblem, in: f) < level else { return nil }
        var s0 = 0.0
        var s = step
        while s <= maxDistance {
            if phi(at: f.emblem + dir * s, in: f) >= level {
                var lo = s0, hi = s
                for _ in 0..<24 {
                    let mid = (lo + hi) / 2
                    if phi(at: f.emblem + dir * mid, in: f) < level { lo = mid } else { hi = mid }
                }
                return (lo + hi) / 2
            }
            s0 = s
            s += step
        }
        return nil
    }
}
