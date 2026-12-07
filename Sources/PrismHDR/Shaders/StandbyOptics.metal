// standby optics: the obsidian darkroom behind the standby screen, drawn as one swiftui .colorEffect
// three organic curved caustic light curtains that sway, ripple + pinch like liquid silk, a luminous
// refraction pulse sweeping through the center emblem every 10s, a faint moving crystal shimmer, a soft
// halo behind the mark, dark "velvet" zones under the text + glass so nothing washes out, and per pixel
// triangular dither so 5k panels never band
//
// kept apart from HDRShaders.metal on purpose: this one pulls in the swiftui metal header, the hdr
// renderer's file stays plain metal so it can still compile at runtime from source
// build-app.sh compiles both into default.metallib, swiftpm excludes this file (no runtime fallback,
// AmbientIdleView swaps in a static blur backdrop when the metallib / function isn't there)
//
// nan safety (this ships under fast math, where tanh(x) is exp(2x) based and overflows to inf / inf for
// x > ~44, and pow(x, y) is exp2(y * log2(x)) so any negative base is nan): no tanh, no pow, every
// divisor is a positive constant or clamped, every exp argument is <= 0 or tiny. StandbyOpticsGPUTests
// renders full frames under fast math + asserts 0 nan / inf / black void pixels

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

namespace standby {

constant float TAU = 6.28318530718;
// every phase below advances in whole multiples of TAU / WRAP, so t wrapping 600 -> 0 is seamless and
// t stays small enough that float precision never shimmers
constant float WRAP = 600.0;
constant float OMEGA = TAU / WRAP;

constant float3 ICE = float3(0.486, 0.784, 1.0);          // #7CC8FF
constant float3 SILVER = float3(0.90, 0.95, 1.0);
constant float3 BASE_TOP = float3(0.031, 0.039, 0.059);   // #080A0F
constant float3 BASE_BOTTOM = float3(0.020, 0.027, 0.043); // #05070B
constant float PEAK = 0.62;

// the hero pulse: 60 laps per wrap = one sweep through the emblem every 10s, centered on it at lap 0.5
// (AmbientIdleView's quartz mark mirrors these so its lens core flares as the pulse crosses)
constant int PULSE_LAPS = 60;
constant float PULSE_REACH = 1.7;

// sine free hash (dave hoskins), stable on every gpu, no float precision stripes at 5k
static float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// flat dark plateau over the copy, elliptical contours, smooth everywhere (order 3 super gaussian).
// r2 is clamped to 8, so exp's argument stays in [-355, 0]; no pow, NaN-safe under fast math
static float ellipseZone(float2 pos, float4 r, float2 pad, float halfR) {
    if (r.z <= 0.0 || r.w <= 0.0) { return 0.0; }
    float2 center = r.xy + r.zw * 0.5;
    float2 radii = max(r.zw * (0.5 * M_SQRT2_F) + pad, float2(1.0));
    float2 q = (pos - center) / (radii * halfR);
    float r2 = min(dot(q, q), 8.0);
    return exp(-0.69314718 * r2 * r2 * r2);
}

// soft shadow hugging a capsule row: 1 inside, gaussian outside, zero slope at the rim
static float capsuleZone(float2 pos, float4 r, float spread) {
    if (r.z <= 0.0 || r.w <= 0.0) { return 0.0; }
    float rad = r.w * 0.5;
    float2 p = pos - (r.xy + r.zw * 0.5);
    float a = max(r.z * 0.5 - rad, 0.0);
    float2 s = float2(p.x - clamp(p.x, -a, a), p.y);
    float d = max(length(s) - rad, 0.0) / max(spread, 1.0);
    return exp(-min(d * d, 64.0));
}

// w is always > 0 at every call site, so the denominator is >= w * w > 0
static float lorentz(float d, float w) {
    float w2 = w * w;
    return w2 / (d * d + w2);
}

// overflow proof smooth step from 0 to 1 (algebraic sigmoid, x * rsqrt(1 + x^2) is bounded for any
// finite x, unlike fast math tanh)
static float softSide(float x) {
    return 0.5 + 0.5 * x * rsqrt(1.0 + x * x);
}

// gaussian bump, the argument is squared first so it never hits pow(negative), + clamped so a far away
// pixel (or an inf from upstream) can never feed exp a huge negative under fast math
static float gauss(float x) {
    return exp(-min(x * x, 64.0));
}

struct Curtain {
    float2 anchor;     // a point the curtain passes through (uv)
    float angle;       // direction in radians, y down like swiftui's rotationEffect
    float amp;         // sway amplitude of the curved centerline
    float freq;        // spatial frequency of the sway
    float bend;        // parabolic bow so it never reads as a straight ruler line
    float width;       // base core width (uv)
    float gain;
    int swayCycles;    // integer cycles per 600s so the wrap is invisible
    int breathCycles;
    float rippleAmp;   // traveling wave that flows along the curtain like liquid silk
    float rippleK;     // its spatial frequency, the sign sets which way it flows
    int rippleCycles;
    float phase;
};

struct CurtainLight {
    float3 rgb;
    float along;  // coordinate along the curtain (uv), for the pulse
    float body;   // core + crest intensity, the pulse rides this
    float glow;   // wide soft falloff, lets the pulse bloom a little off the core
};

// centerline offset at distance v along the curtain, pinned at v = 0 so curtain a always crosses the emblem
static float centerline(float v, Curtain c, float sway, float ripple) {
    float pin = v * v / (v * v + 0.02);
    return c.amp * (sin(c.freq * v + sway) - sin(sway))
         + c.rippleAmp * pin * sin(c.rippleK * v - ripple)
         + c.bend * v * v;
}

// one caustic curtain: analytic distance to a swaying, rippling curve, a lorentzian body (no hard edges), a
// fold crest that concentrates light where the curtain pinches (1 / w), a faint secondary fold for depth,
// and ice cyan dispersion only on the dark side of the fold
static CurtainLight curtain(float2 uv, Curtain c, float t) {
    float2 dir = float2(cos(c.angle), sin(c.angle));
    float2 nrm = float2(-dir.y, dir.x);
    float2 p = uv - c.anchor;
    float v = dot(p, dir);
    float u = dot(p, nrm);

    float sway = float(c.swayCycles) * OMEGA * t + c.phase;
    float ripple = float(c.rippleCycles) * OMEGA * t + c.phase * 2.3;
    // central difference slope, keeps d a true(ish) perpendicular distance however the curve bends
    const float e = 0.0025;
    float f = centerline(v, c, sway, ripple);
    float df = (centerline(v + e, c, sway, ripple) - centerline(v - e, c, sway, ripple)) / (2.0 * e);
    float d = (u - f) * rsqrt(1.0 + df * df);

    // the curtain breathes + pinches, and the pinches travel along it so light visibly flows
    // narrower = brighter (energy stays put)
    float breath = float(c.breathCycles) * OMEGA * t + c.phase * 1.7;
    float pinchWave = (sin(v * 2.6 - breath) + 0.3 * sin(v * 5.1 + 2.0 * breath + 1.3)) / 1.3;
    float pinch = 0.58 + 0.42 * (0.5 + 0.5 * pinchWave);
    float w = c.width * pinch;
    float concentrate = c.width / w;

    // fade the ends so nothing hard stops at a window edge
    float lengthFade = 1.0 / (1.0 + v * v * 0.55);

    float halo = lorentz(d, w * 5.0) * 0.22;
    float core = lorentz(d, w);
    // smooth one sided fold: bright crest on the lit side, falls off quickly on the dark side
    float side = softSide(d / max(w * 0.6, 1e-4));
    float crest = lorentz(d - w * 0.35, w * 0.45) * side;
    float disperse = lorentz(d + w * 1.1, w * 0.7) * (1.0 - side);
    // secondary harmonic fold riding beside the main one, drifting in + out like a second refraction
    float ghostOffset = w * (3.4 + 1.3 * sin(v * 1.9 + breath));
    float ghost = lorentz(d - ghostOffset, w * 0.85) * (0.10 + 0.08 * sin(breath + v * 3.0 + 2.1));

    float white = (halo + core * 0.55 + (crest * 0.9 + ghost) * concentrate) * c.gain * lengthFade;
    float cyan = disperse * 0.55 * concentrate * c.gain * lengthFade;

    CurtainLight out;
    out.rgb = SILVER * white + ICE * cyan;
    out.along = v;
    out.body = (core + crest) * lengthFade * concentrate;
    out.glow = lorentz(d, w * 7.0) * lengthFade;
    return out;
}

// a comet shaped luminous pulse traveling along a curtain: tight leading edge, long silky tail, and an
// envelope that's exactly 0 at the lap wrap so the restart can never pop
static float pulse(float along, float t, int laps, float phase, float direction) {
    float lap = fract(t * float(laps) / WRAP + phase);
    float at = mix(-PULSE_REACH, PULSE_REACH, lap) * direction;
    float ds = (along - at) * direction;
    float shape = ds >= 0.0 ? gauss(ds / 0.13) : gauss(ds / 0.42);
    float s = sin(M_PI_F * lap);
    return shape * s * s;
}

// faint moving crystal: three warped interfering waves, like looking at the dark through slowly moving
// optical glass. smooth 0..1, sharpened w/ plain multiplies
static float crystal(float2 uv, float t) {
    float p1 = 23.0 * OMEGA * t;
    float p2 = 31.0 * OMEGA * t;
    float p3 = 19.0 * OMEGA * t;
    float2 q = uv * 5.0;
    q += 0.45 * float2(sin(q.y * 0.9 + p1), cos(q.x * 0.8 - p2));
    float c = cos(q.x + p3)
            + cos(dot(q, float2(-0.5, 0.866)) - p1)
            + cos(dot(q, float2(-0.5, -0.866)) + p2);
    float s = clamp(0.5 + c / 6.0, 0.0, 1.0);
    return s * s * s;
}

// refractOffset (pt) only bends where the caustic light is sampled (uv): the base gradient, vignette,
// velvet zones + dither stay anchored to the true pixel, so only the light curtains refract + pool into the
// liquid portal's meniscus
static float3 render(float2 pos, float2 size, float t, float scale,
                     float4 textR, float4 dockR, float4 pillR, float2 emblem, float2 refractOffset) {
    float minDim = max(min(size.x, size.y), 1.0);
    float2 uv = (pos + refractOffset - emblem) / minDim;
    float2 screen = pos / max(size, float2(1.0));
    float tw = fmod(max(t, 0.0), WRAP);

    // curtain a: the hero, 23 deg straight through the emblem like the quartz slit
    // sway 23s, breath 13.6s, ripple flows outward every 12.5s
    Curtain a = { float2(0.0), 23.0 * M_PI_F / 180.0, 0.050, 2.1, 0.040, 0.010, 1.05,
                  26, 44, 0.014, 4.2, 48, 0.0 };
    // curtain b: softer, shallower, crossing up toward the edr pill side, ripple flows the other way
    // sway 30s, breath 16.2s, ripple 15s
    Curtain b = { float2(0.30, -0.18), 9.0 * M_PI_F / 180.0, 0.065, 1.6, -0.030, 0.016, 0.55,
                  20, 37, 0.018, -3.4, 40, 1.9 };
    // curtain c: steep + faint, grazing the dock from the lower left
    // sway 19.4s, breath 11.5s, ripple 11.1s
    Curtain c = { float2(-0.36, 0.22), 41.0 * M_PI_F / 180.0, 0.040, 2.6, 0.055, 0.013, 0.42,
                  31, 52, 0.012, 5.0, 54, 4.1 };

    CurtainLight la = curtain(uv, a, tw);
    CurtainLight lb = curtain(uv, b, tw);
    CurtainLight lc = curtain(uv, c, tw);
    float3 light = la.rgb + lb.rgb + lc.rgb;

    // the volumetric crystal gently modulates the curtains + lifts the dark a whisper
    float cr = crystal(uv, tw);
    light *= 0.86 + 0.32 * cr;
    light += mix(SILVER, ICE, 0.35) * (0.010 * cr);

    // hero refraction pulse along curtain a, straight through the liquid glass slab every 10s
    float pa = pulse(la.along, tw, PULSE_LAPS, 0.0, 1.0);
    light += SILVER * pa * (la.body * 0.75 + la.glow * 0.10);
    light += ICE * pa * la.glow * 0.035;
    // gentle counter pulses: b flows back toward the edr pill (12s), c up along the dock (15s)
    float pb = pulse(lb.along, tw, 50, 0.37, -1.0);
    light += SILVER * pb * (lb.body * 0.45 + lb.glow * 0.05);
    float pc = pulse(lc.along, tw, 40, 0.71, 1.0);
    light += mix(SILVER, ICE, 0.4) * pc * (lc.body * 0.40 + lc.glow * 0.05);

    // soft optical ambient halo behind the emblem, breathing w/ the hero curtain + flaring as the pulse
    // crosses the slab
    float lap = fract(tw * float(PULSE_LAPS) / WRAP);
    float flare = gauss((lap - 0.5) * (2.0 * PULSE_REACH) / 0.22);
    float breathA = float(a.breathCycles) * OMEGA * tw;
    float haloBreath = 0.85 + 0.15 * sin(breathA + 0.6);
    float r2 = dot(uv, uv);
    light += mix(ICE, float3(1.0), 0.55)
           * ((0.050 * haloBreath + 0.030 * flare) * exp(-r2 / 0.030) + 0.020 * exp(-r2 / 0.20));

    // velvet contrast zones so the copy + glass sit on dark, never flip light / dark under the beam
    // organic elliptical plateau under the copy + capsule hugging shadows under both toolbar halves
    float vt = ellipseZone(pos, textR, float2(28.0, 34.0), 1.18);
    float vd = capsuleZone(pos, dockR, 30.0);
    float vp = capsuleZone(pos, pillR, 26.0);
    float velvet = mix(1.0, 0.07, vt) * mix(1.0, 0.22, vd) * mix(1.0, 0.25, vp);

    // soft shoulder tone curve, light never clips past PEAK (light >= 0, so the exp argument is <= 0)
    float3 toned = PEAK * (1.0 - exp(-max(light, 0.0) * velvet / PEAK));

    float3 base = mix(BASE_TOP, BASE_BOTTOM, smoothstep(0.0, 1.0, screen.y));
    float2 corner = (screen - 0.5) * float2(size.x / minDim, size.y / minDim);
    float vignette = 1.0 - 0.38 * smoothstep(0.35, 1.25, length(corner));

    float3 col = (base + toned) * vignette;

    // triangular dither at device pixel granularity, +-1 lsb, kills 8 bit banding in the deep gradients
    float2 px = floor(pos * max(scale, 1.0));
    float n = hash12(px) + hash12(px + float2(37.0, 17.0)) - 1.0;
    col += n / 255.0;

    return clamp(col, 0.0, 1.0);
}

// MARK: liquid portal

// ---- liquid portal field: kept verbatim in HDRShaders.metal (namespace portal) + StandbyOptics.metal
// (namespace standby), mirrored on the cpu by LiquidPortalMath.swift. one organic water surface, both
// halves of the stage evaluate it at the same window point (pt) + clock, so the darkroom's lip and the
// live picture's refraction meet exactly on the front
//
// fast math safe: no pow, no tanh, no atan2. every exp argument is clamped <= 0, every sqrt argument is
// >= 4 (or clamped), every divisor is a positive constant or clamped. phases are whole cycles per 600 s

constant float PORTAL_TAU = 6.28318530718;
constant float PORTAL_WRAP = 600.0;
// the hero beam axis (23 deg, y down, the quartz slit + curtain a) + its perpendicular
constant float2 PORTAL_AXIS = float2(0.92050485, 0.39073113);
constant float2 PORTAL_PERP = float2(-0.39073113, 0.92050485);
// dual softbox studio rig, as half vectors for a viewer looking straight down -z (v = +z):
// key #1 upper left cool silver white, rim #2 lower right ice cyan bounce
constant float3 PORTAL_KEY_H = float3(-0.1930, -0.3585, 0.9134);
constant float3 PORTAL_RIM_H = float3(0.2731, 0.3228, 0.9062);
// the key's screen space heading (toward the light, y down)
constant float2 PORTAL_KEY_DIR = float2(-0.4739, -0.8806);
// water / glass at normal incidence
constant float PORTAL_F0 = 0.032;

static float portalGauss(float x) {
    return exp(-min(x * x, 64.0));
}

// whole cycles per wrap as an exact phase in [0, TAU): fract keeps it small so float precision never
// shimmers late in the 600 s loop
static float portalCyclePhase(float cycles, float t) {
    return PORTAL_TAU * fract(cycles * t / PORTAL_WRAP);
}

// farthest window corner from the emblem (pt)
static float portalCornerDistance(float2 emblem, float2 size) {
    return max(max(distance(emblem, float2(0.0)), distance(emblem, float2(size.x, 0.0))),
               max(distance(emblem, float2(0.0, size.y)), distance(emblem, size)));
}

// 2d c-infinity domain warped fluid flow, |f| <= 1.07. its jacobian is bounded by 2.42 per unit of q, so the
// 0.085 * minDim displacement over q = rel / (0.28 * minDim) is <= 0.735 lipschitz, under the 0.925 the
// anisotropic shaping keeps: the warp is a diffeomorphism (no folds, no detached islands)
static float2 portalFluidFlow(float2 q, float tw) {
    float p1 = portalCyclePhase(270.0, tw);
    float p2 = portalCyclePhase(330.0, tw);
    float p3 = portalCyclePhase(390.0, tw);
    float2 w = q + 0.25 * float2(sin(1.7 * q.y + p1), sin(1.5 * q.x - p2));
    return float2(0.50 * sin(1.1 * w.y + 0.6 * w.x + p2 + 0.7) + 0.25 * sin(1.9 * w.y - 1.3 * w.x - p3 + 2.1),
                  0.50 * sin(1.2 * w.x - 0.5 * w.y - p1 + 1.9) + 0.25 * sin(1.7 * w.x + 1.4 * w.y + p3 + 4.0));
}

struct PortalField {
    float phi;   // organic signed distance to the front (pt): > 0 darkroom, < 0 water (live picture)
    float swell; // broad screen space sheet swell, 0..1
    float cap;   // domain warped capillary dimples, -1..1
};

// the organic, non circular wavefront: 23 deg anisotropic elongation, a fluid domain warp (~68 pt tongues
// on an 800 pt window), a smoothed norm (no cusp at the emblem) + a secondary organic lobe
static PortalField portalEval(float2 pos, float2 emblem, float tw, float env, float R, float minDim) {
    float2 rel = pos - emblem;
    float k = 0.75 * env;
    float along = dot(rel, PORTAL_AXIS) * mix(1.0, 0.90, k);
    float across = dot(rel, PORTAL_PERP) * mix(1.0, 1.10, k);
    float2 relShaped = PORTAL_AXIS * along + PORTAL_PERP * across;
    float2 qMacro = rel / (minDim * 0.28);
    float2 flow = portalFluidFlow(qMacro, tw);
    float2 pWarped = relShaped + flow * (env * 0.085 * minDim);
    float dWarped = sqrt(dot(pWarped, pWarped) + 4.0) - 2.0;
    float lobe = sin(dot(qMacro, float2(1.3, -0.8)) + portalCyclePhase(210.0, tw) + 0.4)
               * cos(dot(qMacro, float2(0.7, 1.1)) - portalCyclePhase(150.0, tw) + 1.3);

    PortalField f;
    f.phi = dWarped + env * 0.026 * minDim * lobe - R;

    // three non orthogonal broad sheet swells travelling across the screen (plane waves, never radial)
    float2 qs = rel / (minDim * 0.06);
    float s1 = sin(dot(qs, float2(0.82, 0.31)) - portalCyclePhase(420.0, tw));
    float s2 = sin(dot(qs, float2(-0.36, 0.88)) - portalCyclePhase(480.0, tw) + 1.7);
    float s3 = sin(dot(qs, float2(0.58, -0.66)) + portalCyclePhase(540.0, tw) + 3.1);
    f.swell = 0.5 + (s1 + 0.8 * s2 + 0.6 * s3) / 4.8;

    // capillary dimples riding the same fluid flow: three incommensurate plane waves (quasi periodic, never a
    // lattice), alive only in the ~150 pt just behind the front so the interior settles into flat glass
    float2 qc = rel / (minDim * 0.018) + 1.6 * flow;
    float c1 = sin(dot(qc, float2(0.93, 0.37)) - portalCyclePhase(900.0, tw));
    float c2 = sin(dot(qc, float2(-0.41, 0.89)) + portalCyclePhase(780.0, tw) + 0.9);
    float c3 = sin(dot(qc, float2(0.71, -1.14)) + portalCyclePhase(660.0, tw) + 2.3);
    f.cap = (c1 + 0.8 * c2 + 0.6 * c3) / 2.4 * portalGauss(max(-f.phi, 0.0) / 150.0);
    return f;
}

// the unified 3d liquid heightfield: an asymmetric raised meniscus lens ridge riding the front + one
// monotonically calming wake behind it that settles into flat glass. 0 everywhere at rest (env 0)
static float portalHeight(PortalField f, float env) {
    float meniscus = (0.72 * portalGauss((f.phi + 8.0) / 24.0) + 0.52 * portalGauss((f.phi + 44.0) / 56.0))
                   * (0.85 + 0.30 * f.swell);
    float behind = max(-f.phi, 0.0);
    // 1 - smoothstep(-28, 14, phi): metal leaves smoothstep w/ edge0 > edge1 undefined
    float wake = (1.0 - smoothstep(-28.0, 14.0, f.phi)) * exp(-min(behind / 210.0, 16.0))
               * (0.34 * f.swell + 0.14 * f.cap);
    return env * (meniscus + wake);
}

struct PortalSurface {
    float phi;
    float height;
    float3 normal;      // unit, +z toward the viewer, xy points downhill
    float causticCurve; // -laplacian(height) per pt^2: > 0 on convex crests (focus light), < 0 in troughs
};

// 5 tap central differences (eps 2 pt) -> normal + curvature
static PortalSurface portalSurface(float2 pos, float2 emblem, float tw, float env, float R, float minDim,
                                   float heightScale) {
    const float eps = 2.0;
    PortalField c = portalEval(pos, emblem, tw, env, R, minDim);
    float hC = portalHeight(c, env);
    float hE = portalHeight(portalEval(pos + float2(eps, 0.0), emblem, tw, env, R, minDim), env);
    float hW = portalHeight(portalEval(pos - float2(eps, 0.0), emblem, tw, env, R, minDim), env);
    float hS = portalHeight(portalEval(pos + float2(0.0, eps), emblem, tw, env, R, minDim), env);
    float hN = portalHeight(portalEval(pos - float2(0.0, eps), emblem, tw, env, R, minDim), env);
    float dHdx = (hE - hW) * (0.5 / eps);
    float dHdy = (hS - hN) * (0.5 / eps);
    float lap = (hE + hW + hS + hN - 4.0 * hC) * (1.0 / (eps * eps));

    PortalSurface s;
    s.phi = c.phi;
    s.height = hC;
    // z is 1, so the length is >= 1: normalize can never divide by 0
    s.normal = normalize(float3(-dHdx * heightScale, -dHdy * heightScale, 1.0));
    s.causticCurve = -lap;
    return s;
}

// ggx / trowbridge-reitz microfacet lobe normalized to peak 1 at ndh 1 (no pow). a2 = alpha^2
static float portalGGX(float ndh, float a2) {
    float d = ndh * ndh * (a2 - 1.0) + 1.0;
    float r = a2 / max(d, 1e-4);
    return r * r;
}

// schlick fresnel w/ an exact integer 5th power
static float portalSchlick(float cosTheta) {
    float m = clamp(1.0 - cosTheta, 0.0, 1.0);
    float m2 = m * m;
    return PORTAL_F0 + (1.0 - PORTAL_F0) * (m2 * m2 * m);
}

// one softbox: a tight core lobe + a broader shoulder
static float portalSoftbox(float3 n, float3 h, float alphaCore, float alphaBroad) {
    float ndh = saturate(dot(n, h));
    return 0.7 * portalGGX(ndh, alphaCore * alphaCore) + 0.3 * portalGGX(ndh, alphaBroad * alphaBroad);
}
// ---- end liquid portal field

// the key softbox's light direction (v reflected about PORTAL_KEY_H), lights the meniscus wall
constant float3 PORTAL_KEY_L = float3(-0.3526, -0.6549, 0.6686);

} // namespace standby

// iris: the standby <-> live liquid portal, 0 = closed (the whole darkroom, bit identical to the plain
// standby render), 1 = fully open (transparent edge to edge, the live picture shows). in between the shared
// organic water surface (portalSurface, the same field HDRShaders.metal refracts the live picture through)
// parts the darkroom along an organic, non circular front: the caustic curtains refract + pool into its
// raised meniscus, and only the darkroom side lip carries light: a 3d lit prismatic meniscus wall, the
// dual softbox wet reflections w/ fresnel + a soft bevel shadow. behind the front (phi < -16) this layer
// is exactly empty, so the refracted live hdr picture + its own hdr wake shine through unobstructed.
// every effect scales w/ env = sin(pi p). strictly premultiplied (rgb <= alpha), zero pow / tanh / atan2
[[ stitchable ]] half4 standbyOptics(float2 pos, half4 _c, float2 size, float t, float scale,
                                     float4 textR, float4 dockR, float4 pillR, float2 emblem, float iris) {
    (void)_c;
    // exact paths at rest: the plain darkroom, or nothing at all
    if (iris <= 0.0001) {
        return half4(half3(standby::render(pos, size, t, scale, textR, dockR, pillR, emblem, float2(0.0))), 1.0h);
    }
    if (iris >= 0.9999) { return half4(0.0h); }

    float p = clamp(iris, 0.0, 1.0);
    float tw = fmod(max(t, 0.0), standby::WRAP);
    float env = max(sin(M_PI_F * p), 0.0);
    float minDim = max(min(size.x, size.y), 1.0);
    float R = p * (standby::portalCornerDistance(emblem, size) + 96.0) - 32.0;
    standby::PortalSurface surf = standby::portalSurface(pos, emblem, tw, env, R, minDim, 28.0);
    float phi = surf.phi;
    float3 n = surf.normal;

    // darkroom caustic refraction: the curtains are sampled through the meniscus' own slope, so they bend +
    // pool into the raised lip (focusing on its convex crest) instead of being cut by the front
    float outerBand = standby::portalGauss((phi - 6.0) / 38.0);
    float2 refractOffset = -n.xy * (54.0 * env * outerBand);
    float3 col = standby::render(pos, size, t, scale, textR, dockR, pillR, emblem, refractOffset);
    col *= 1.0 + clamp(surf.causticCurve * 160.0, -0.15, 0.55) * env * outerBand;

    // organic parting, 0 inside the water
    float a = smoothstep(-14.0, 14.0, phi);
    // the lip: nothing below reaches past phi = -16 into the water
    float lip = smoothstep(-16.0, 4.0, phi);
    float outerWet = lip * outerBand * env;
    float wet = saturate(length(n.xy) * 4.5);

    float3 rgb = col * a;

    // 3d lit prismatic meniscus wall: lambert on the key softbox, red leads outside, blue trails inside.
    // brightest where the wall faces the key, a whisper on the far side, so it never reads as a ring
    float wallLit = saturate((dot(n, standby::PORTAL_KEY_L) - 0.45) / 0.55);
    float gR = standby::portalGauss((phi - 4.4) / 6.0);
    float gG = standby::portalGauss((phi - 2.0) / 6.0);
    float gB = standby::portalGauss((phi + 0.4) / 6.0);
    rgb += float3(0.80 * gR, 0.90 * gG, 1.00 * gB) * (env * lip * (0.10 + 0.40 * wallLit));

    // dual softbox wet studio reflections (ggx alpha 0.14 / 0.24 key, 0.16 / 0.28 rim) w/ schlick fresnel,
    // only where the lip is actually curved
    float fresnelGain = standby::portalSchlick(n.z) / standby::PORTAL_F0;
    float key = standby::portalSoftbox(n, standby::PORTAL_KEY_H, 0.14, 0.24);
    float rim = standby::portalSoftbox(n, standby::PORTAL_RIM_H, 0.16, 0.28);
    rgb += (standby::SILVER * (0.42 * key) + standby::ICE * (0.26 * rim)) * (outerWet * wet * fresnelGain);

    // soft bevel shadow on the flank turned away from the key
    float away = saturate(-dot(n.xy, standby::PORTAL_KEY_DIR) * 2.5);
    float shade = 0.30 * away * outerWet;
    rgb *= 1.0 - shade;

    // strictly premultiplied: the shadow only adds coverage (alpha w/o light) over the water side of the
    // lip, light never exceeds its own alpha
    rgb = max(rgb, float3(0.0));
    float alpha = a + (1.0 - a) * clamp(shade, 0.0, 0.35);
    alpha = clamp(max(alpha, max(rgb.r, max(rgb.g, rgb.b))), 0.0, 1.0);
    return half4(half3(min(rgb, float3(alpha))), half(alpha));
}
