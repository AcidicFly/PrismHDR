// HDRShaders.metal - prismhdr's whole gpu pipeline
//
// pass 0 (compute, 1/8 + 1/32 res, only w/ deband on): summary pyramid of the source in the code value
//   domain, per block mean + how flat it is (one quantization band or real detail)
// pass 1 (compute, source res): ycbcr fetch (nv12 / p010 / 4:2:2 packed / bgra) -> mip guided shadow aware
//   deband + black safe grain in the code value domain -> r'g'b' (still pq / hlg / gamma encoded) into rgba16f
// pass 2 (fragment, drawable res): catmull-rom / bilinear / nearest / supersampled scaling + optional cas
//   sharpen on the non-linear signal (scaling in linear light makes nasty dark halos around bright hud
//   bits) -> eotf to absolute nits in bt.2020 -> bt.2390 roll-off from the transfer's *effective* source
//   peak into the display's edr headroom -> diagnostics -> dither
//
// every uniform struct is built from 16 byte vectors only so the swift side can't get the layout wrong

#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------------------------
// shared structs (mirror of DecodeUniforms / PresentUniforms in PrismHDRCore/ShaderUniforms.swift)
// ---------------------------------------------------------------------------------------------

struct DecodeUniforms {
    float4 rowR;        // rgb.r = dot(rowR.xyz, texel) + rowR.w
    float4 rowG;
    float4 rowB;
    float4 sourceInfo;  // xy: luma size px, zw: 1 / luma size
    float4 chromaInfo;  // xy: chroma siting nudge in luma px, zw: unused
    float4 deband;      // x: 1 = deband on, y: shadow boost, z: grain, w: one source code (texel units)
    float4 debandFlat;  // x/y: 8x8 block range soft limit lo / hi, z/w: 32x32 mean drift lo / hi (texel units)
    float4 debandGuard; // x/y: pixel vs guide limit lo / hi, z: luma black level, w: shadow end (black + 48 codes)
    uint4 layout;       // x: 0 biplanar / 1 packed yuvs / 2 rgb / 3 packed 2vuy, y: frame index,
                        // z: per-session seed, w: 1 = neutral (rgb) grain
};

struct PresentUniforms {
    float4 sourceSize;  // xy: intermediate size px, zw: 1 / size
    float4 luminance;   // x: paper white nits, y: target peak nits, z: effective source peak nits for this
                        // transfer (pq metadata / hlg display peak / sdr white + boost), w: hlg display peak
    float4 params;      // x: sharpness 0..1, y: sdr highlight boost 0..1, z: split position 0..1, w: sdr gamma
    float4 viewport;    // xy: viewport size px, z: scale factor (output / source), w: unused
    uint4 modes;        // x: transfer 0 sdr / 1 pq / 2 hlg, y: primaries 0 bt709 / 1 bt2020,
                        // z: output 0 linear edr / 1 native pq / 2 snapshot pq / 3 snapshot linear,
                        // w: curve 0 bt2390 / 1 clip / 2 passthrough
    uint4 flags;        // x: scaling 0 catmull-rom / 1 bilinear / 2 nearest / 3 supersample, y: false color,
                        // z: split compare, w: frame index
    float4 portal;      // liquid portal: x iris (0..1, 0 or 1 = off), y t (0..600 s), z backing scale, w live dim
    float4 portalGeom;  // xy: window size (pt), zw: emblem centre (pt, window space)
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

// ---------------------------------------------------------------------------------------------
// constants
// ---------------------------------------------------------------------------------------------

constant float kPQ_M1 = 0.1593017578125;   // 2610 / 16384
constant float kPQ_M2 = 78.84375;          // 2523 / 4096 * 128
constant float kPQ_C1 = 0.8359375;         // 3424 / 4096
constant float kPQ_C2 = 18.8515625;        // 2413 / 4096 * 32
constant float kPQ_C3 = 18.6875;           // 2392 / 4096 * 32
constant float kPQ_PEAK = 10000.0;

constant float kHLG_A = 0.17883277;
constant float kHLG_B = 0.28466892;
constant float kHLG_C = 0.55991073;

constant float3 kLuma2020 = float3(0.2627, 0.6780, 0.0593);
constant float3 kLuma709 = float3(0.2126, 0.7152, 0.0722);

// bt.2087 linear bt.709 -> bt.2020, column major (each float3 is one input channel's contribution)
constant float3x3 kBT709ToBT2020 = float3x3(float3(0.627403896, 0.069097289, 0.016391439),
                                            float3(0.329283039, 0.919540395, 0.088013308),
                                            float3(0.043313065, 0.011362316, 0.895595253));

// the portal's softbox tints (linear bt.2020): cool silver white key, ice cyan rim bounce
constant float3 kPortalKeyTint = float3(0.92, 0.96, 1.0);
constant float3 kPortalRimTint = float3(0.55, 0.84, 1.0);

constexpr sampler kLinearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler kNearestClamp(coord::normalized, address::clamp_to_edge, filter::nearest);

// ---------------------------------------------------------------------------------------------
// transfer functions
// ---------------------------------------------------------------------------------------------

// pq signal -> absolute nits
static float3 pqEOTF(float3 signal) {
    float3 p = powr(clamp(signal, 0.0, 1.0), 1.0 / kPQ_M2);
    float3 numerator = max(p - kPQ_C1, 0.0);
    float3 denominator = max(kPQ_C2 - kPQ_C3 * p, 1e-6);
    return kPQ_PEAK * powr(numerator / denominator, 1.0 / kPQ_M1);
}

static float pqEOTF1(float signal) {
    return pqEOTF(float3(signal)).x;
}

// absolute nits -> pq signal
static float3 pqInverseEOTF(float3 nits) {
    float3 y = clamp(nits / kPQ_PEAK, 0.0, 1.0);
    float3 ym = powr(y, kPQ_M1);
    return powr((kPQ_C1 + kPQ_C2 * ym) / (1.0 + kPQ_C3 * ym), kPQ_M2);
}

static float pqInverseEOTF1(float nits) {
    return pqInverseEOTF(float3(nits)).x;
}

// hlg signal -> scene linear 0..1
static float hlgInverseOETF1(float e) {
    return e <= 0.5 ? (e * e) / 3.0 : (exp((e - kHLG_C) / kHLG_A) + kHLG_B) / 12.0;
}

static float3 hlgInverseOETF(float3 e) {
    e = clamp(e, 0.0, 1.0);
    return float3(hlgInverseOETF1(e.x), hlgInverseOETF1(e.y), hlgInverseOETF1(e.z));
}

// bt.2100 ootf, scene linear -> display nits for a display peaking at lw
static float3 hlgOOTF(float3 scene, float lw) {
    float ys = max(dot(scene, kLuma2020), 1e-6);
    float gamma = 1.2 + 0.42 * log10(max(lw, 1.0) / 1000.0);
    return lw * powr(ys, gamma - 1.0) * scene;
}

// ---------------------------------------------------------------------------------------------
// bt.2390 eetf (pq domain, matches BT2390.eetf in HDRMath.swift)
// ---------------------------------------------------------------------------------------------

static float bt2390EETF(float signal, float sourcePeakPQ, float targetPeakPQ) {
    if (targetPeakPQ >= sourcePeakPQ || sourcePeakPQ <= 0.0) {
        return signal;
    }
    float maxLum = targetPeakPQ / sourcePeakPQ;
    float e1 = clamp(signal / sourcePeakPQ, 0.0, 1.0);
    float ks = max(1.5 * maxLum - 0.5, 0.0);
    // once the knee clamps to 0 (maxLum < 1/3) a unit start slope overshoots maxLum + bends back down,
    // so flatten it to the steepest monotonic tangent, 3 * maxLum (BT2390.startSlope)
    float startSlope = ks > 0.0 ? 1.0 : min(1.0, 3.0 * maxLum);
    float e2 = e1;
    if (e1 >= ks && ks < 1.0) {
        float t = (e1 - ks) / (1.0 - ks);
        float t2 = t * t;
        float t3 = t2 * t;
        e2 = (2.0 * t3 - 3.0 * t2 + 1.0) * ks
           + (t3 - 2.0 * t2 + t) * (1.0 - ks) * startSlope
           + (-2.0 * t3 + 3.0 * t2) * maxLum;
    }
    return e2 * sourcePeakPQ;
}

// tone maps on max(r,g,b) and rescales the triplet, so hue + saturation survive the roll-off
// instead of everything bright drifting towards white like per-channel mapping does
static float3 toneMapNits(float3 nits, float sourcePeak, float targetPeak, uint curve) {
    nits = max(nits, 0.0);
    if (curve == 2u) {
        return nits;
    }
    if (curve == 1u) {
        return min(nits, float3(targetPeak));
    }
    float peak = max(max(nits.r, nits.g), nits.b);
    if (peak <= 0.0 || targetPeak >= sourcePeak) {
        return min(nits, float3(max(targetPeak, sourcePeak)));
    }
    float mapped = pqEOTF1(bt2390EETF(pqInverseEOTF1(peak), pqInverseEOTF1(sourcePeak), pqInverseEOTF1(targetPeak)));
    return nits * (mapped / peak);
}

// ---------------------------------------------------------------------------------------------
// noise
// ---------------------------------------------------------------------------------------------

// jimenez interleaved gradient noise, w/ a per frame offset so the grain never sits still. the frame index
// only ever counts up, so the 64 offsets cycle evenly instead of freezing on one pattern
static float interleavedGradientNoise(float2 position, uint frame) {
    position += 5.588238 * float(frame & 63u);
    return fract(52.9829189 * fract(dot(position, float2(0.06711056, 0.00583715))));
}

// ---------------------------------------------------------------------------------------------
// pass 1: decode + deband
// ---------------------------------------------------------------------------------------------

// one packed 4:2:2 pair (one rgba8 texel = 2 pixels) as (y0, cb, y1, cr), whichever byte order it came in
static float4 packedPair(texture2d<float> plane0, uint layout, int pairX, int y) {
    int pairs = int(plane0.get_width());
    float4 t = plane0.read(uint2(clamp(pairX, 0, pairs - 1), y));
    // 'yuvs' bytes are Y0 Cb Y1 Cr, '2vuy' bytes are Cb Y0 Cr Y1
    return layout == 3u ? float4(t.g, t.r, t.a, t.b) : t;
}

// returns raw normalized texel values ordered (y, cb, cr), or (r, g, b) for rgb sources
static float3 fetchSource(texture2d<float> plane0,
                          texture2d<float> plane1,
                          constant DecodeUniforms &u,
                          int2 pixel) {
    int2 size = int2(u.sourceInfo.xy);
    pixel = clamp(pixel, int2(0), size - 1);

    if (u.layout.x == 1u || u.layout.x == 3u) {
        // packed 4:2:2 mapped as plain rgba8 at half width + unpacked by hand (metal's gbgr422 / bgrg422
        // formats already filter chroma, which on top of ours would blur it twice). chroma is co-sited w/
        // the even pixel, so even pixels take their pair's chroma as is and odd pixels sit exactly halfway
        // to the next pair's sample: plain linear interpolation, nothing else
        int pairX = pixel.x >> 1;
        float4 pair = packedPair(plane0, u.layout.x, pairX, pixel.y);
        bool odd = (pixel.x & 1) != 0;
        float luma = odd ? pair.z : pair.x;
        float2 chroma = float2(pair.y, pair.w);
        int pairs = int(plane0.get_width());
        if (odd && pairX + 1 < pairs && pixel.x + 1 < size.x) {
            float4 next = packedPair(plane0, u.layout.x, pairX + 1, pixel.y);
            chroma = 0.5 * (chroma + float2(next.y, next.w));
        }
        return float3(luma, chroma.x, chroma.y);
    }

    if (u.layout.x == 2u) {
        return plane0.read(uint2(pixel)).rgb;
    }

    // bi-planar (nv12 / p010 / p210 / p410): luma read 1:1, chroma bilinear w/ the siting nudge so
    // left-sited 4:2:0 chroma lands exactly where it was captured
    float y = plane0.read(uint2(pixel)).r;
    float2 uv = (float2(pixel) + 0.5 + u.chromaInfo.xy) * u.sourceInfo.zw;
    float2 c = plane1.sample(kLinearClamp, uv).rg;
    return float3(y, c.x, c.y);
}

// deband works on luma for ycbcr, on bt.709 luma for the rare bgra source
static float debandLuma(float3 c, constant DecodeUniforms &u) {
    return u.layout.x == 2u ? dot(c, kLuma709) : c.x;
}

// 1 at pq black (y 16 limited / 0 full), fading to 0 by y 64 where 8 bit pq steps stop being huge
static float shadowAmount(float luma, constant DecodeUniforms &u) {
    return 1.0 - smoothstep(u.debandGuard.z, u.debandGuard.w, luma);
}

// pass 0a: one texel per 8x8 source block. rgb = mean (y, cb, cr), a = how flat the block is (1 == one
// quantization band, 0 == real detail). 8 bit bands sit exactly 1 code apart, so a block spanning <= ~1 code
// is a band and anything spanning 2+ codes is texture / an edge, no matter how dark
kernel void debandSummarize(texture2d<float> plane0 [[texture(0)]],
                            texture2d<float> plane1 [[texture(1)]],
                            texture2d<float, access::write> level8 [[texture(2)]],
                            constant DecodeUniforms &u [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= level8.get_width() || gid.y >= level8.get_height()) {
        return;
    }
    int2 base = int2(gid) * 8;
    int2 size = int2(u.sourceInfo.xy);
    float3 sum = float3(0.0);
    float3 lo = float3(1e4);
    float3 hi = float3(-1e4);
    float count = 0.0;
    for (int y = 0; y < 8; ++y) {
        for (int x = 0; x < 8; ++x) {
            int2 p = base + int2(x, y);
            if (p.x >= size.x || p.y >= size.y) {
                continue;
            }
            float3 c = fetchSource(plane0, plane1, u, p);
            sum += c;
            lo = min(lo, c);
            hi = max(hi, c);
            count += 1.0;
        }
    }
    float3 mean = sum / max(count, 1.0);
    float3 span = hi - lo;
    float range = max(max(span.x, span.y), span.z);
    float flat = 1.0 - smoothstep(u.debandFlat.x, u.debandFlat.y, range);
    level8.write(float4(mean, flat), gid);
}

// pass 0b: one texel per 4x4 of those (32x32 source px). flat only if every 8x8 child is a band *and* the
// child means drift no more than a gentle gradient would (a bit more slack in deep pq shadows)
kernel void debandSummarizeCoarse(texture2d<float> level8 [[texture(0)]],
                                  texture2d<float, access::write> level32 [[texture(1)]],
                                  constant DecodeUniforms &u [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= level32.get_width() || gid.y >= level32.get_height()) {
        return;
    }
    int2 base = int2(gid) * 4;
    int2 size = int2(level8.get_width(), level8.get_height());
    float3 sum = float3(0.0);
    float3 lo = float3(1e4);
    float3 hi = float3(-1e4);
    float childFlat = 1.0;
    float count = 0.0;
    for (int y = 0; y < 4; ++y) {
        for (int x = 0; x < 4; ++x) {
            int2 p = base + int2(x, y);
            if (p.x >= size.x || p.y >= size.y) {
                continue;
            }
            float4 t = level8.read(uint2(p));
            sum += t.rgb;
            lo = min(lo, t.rgb);
            hi = max(hi, t.rgb);
            childFlat = min(childFlat, t.a);
            count += 1.0;
        }
    }
    float3 mean = sum / max(count, 1.0);
    float3 drift = hi - lo;
    float spread = max(max(drift.x, drift.y), drift.z);
    float relax = 1.0 + u.deband.y * shadowAmount(debandLuma(mean, u), u);
    float flat = childFlat * (1.0 - smoothstep(u.debandFlat.z * relax, u.debandFlat.w * relax, spread));
    level32.write(float4(mean, flat), gid);
}

// bilinear guide over one summary level where only flat texels vote: a block w/ a real edge in it can't
// drag its mean onto the flat side next to it. rgb = guide, a = confidence (bilinear weight of flat texels)
static float4 flatGuide(texture2d<float> level, float2 pixelCenter, float block) {
    float2 p = pixelCenter / block - 0.5;
    float2 cell = floor(p);
    float2 f = p - cell;
    int2 base = int2(cell);
    int2 maxTexel = int2(level.get_width(), level.get_height()) - 1;
    float3 guide = float3(0.0);
    float confidence = 0.0;
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            float4 t = level.read(uint2(clamp(base + int2(i, j), int2(0), maxTexel)));
            float w = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y) * t.a;
            guide += t.rgb * w;
            confidence += w;
        }
    }
    return float4(confidence > 1e-5 ? guide / confidence : float3(0.0), confidence);
}

kernel void decodeToIntermediate(texture2d<float> plane0 [[texture(0)]],
                                 texture2d<float> plane1 [[texture(1)]],
                                 texture2d<float, access::write> output [[texture(2)]],
                                 texture2d<float> level8 [[texture(3)]],
                                 texture2d<float> level32 [[texture(4)]],
                                 constant DecodeUniforms &u [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    int2 pixel = int2(gid);
    float3 color = fetchSource(plane0, plane1, u, pixel);

    if (u.deband.x > 0.0) {
        float2 center = float2(gid) + 0.5;
        float4 fine = flatGuide(level8, center, 8.0);
        if (fine.a > 1e-4) {
            // the 32 px guide is the smooth one: lean on it wherever the whole 32x32 neighbourhood is one band,
            // fall back to the 8 px guide near detail. it may only refine the 8 px guide within a band (~1 code),
            // never drag it across a step: next to an edge the masked coarse lookup can be voted for by the
            // other side's blocks only
            float4 coarse = flatGuide(level32, center, 32.0);
            float3 gap = abs(coarse.rgb - fine.rgb);
            float agree = 1.0 - smoothstep(u.debandFlat.x, u.debandFlat.y, max(max(gap.x, gap.y), gap.z));
            float3 guide = mix(fine.rgb, coarse.rgb, saturate(coarse.a) * agree);
            float luma = debandLuma(color, u);
            float relax = 1.0 + u.deband.y * shadowAmount(luma, u);
            // per channel: a pixel further than ~1 code from its guide is real detail and keeps its value,
            // so hud text, specular glints + 2-3 code texture stay bit exact
            float3 distance = abs(color - guide);
            float3 keep = smoothstep(float3(u.debandGuard.x * relax), float3(u.debandGuard.y * relax), distance);
            float3 weight = saturate(fine.a) * (1.0 - keep);
            color = mix(color, guide, weight);

            // zero mean triangular ign grain, only where it actually smoothed something + faded to nothing at
            // true black, so the black floor stays black instead of fizzing grey
            float blackFade = smoothstep(u.debandGuard.z + 0.25 * u.deband.w, u.debandGuard.z + 2.5 * u.deband.w, luma);
            float amount = u.deband.z * blackFade * max(max(weight.x, weight.y), weight.z);
            if (amount > 0.0) {
                float noise = interleavedGradientNoise(float2(gid), u.layout.y)
                            + interleavedGradientNoise(float2(gid.yx) + 7.3, u.layout.y + 17u) - 1.0;
                color += (u.layout.w != 0u ? float3(noise) : float3(noise, 0.0, 0.0)) * amount;
            }
        }
    }

    float3 rgb = float3(dot(u.rowR.xyz, color) + u.rowR.w,
                        dot(u.rowG.xyz, color) + u.rowG.w,
                        dot(u.rowB.xyz, color) + u.rowB.w);
    output.write(float4(clamp(rgb, 0.0, 1.0), 1.0), gid);
}

// ---------------------------------------------------------------------------------------------
// liquid portal: the standby <-> live water surface on the live picture itself
// ---------------------------------------------------------------------------------------------
// the swiftui darkroom (StandbyOptics.metal) parts along the front of this exact field + draws the
// darkroom side lip, this pass bends the live hdr picture through the same surface (snell refraction w/
// rgb dispersion) + lights it in true hdr nits. kept self contained (a namespace copy of the shared block,
// not an include) so this file still compiles at runtime from source

namespace portal {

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

// closed form snell refraction thru a flat bottomed liquid slab depthPt deep: the lateral shift (pt) of
// the ray that leaves the surface along -z, for relative index eta (air / water ~ 0.72). n.xy points
// downhill, so the picture is pulled toward the crest (a convex lens magnifies). the sqrt argument is
// clamped >= 0.01, never total internal reflection noise
static float2 snellOffsetPt(float3 n, float depthPt, float eta) {
    float nz = n.z;
    float k = sqrt(max(1.0 - eta * eta * (1.0 - nz * nz), 0.01));
    return -n.xy * (depthPt * (1.0 - (eta * nz) / k));
}

} // namespace portal

// ---------------------------------------------------------------------------------------------
// pass 2: present
// ---------------------------------------------------------------------------------------------

vertex VertexOut fullscreenVertex(uint vertexID [[vertex_id]]) {
    // one oversized triangle covers the viewport, no vertex buffer needed
    float2 grid = float2(float((vertexID << 1u) & 2u), float(vertexID & 2u));
    VertexOut out;
    out.position = float4(grid * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    out.uv = grid;
    return out;
}

// catmull-rom w/ the 9 bilinear tap trick: the two positive middle weights fold into one bilinear fetch
// per axis, which gives the exact same result as the full 16 tap kernel for a fraction of the cost
static float3 sampleCatmullRom(texture2d<float> source, float2 uv, float2 size, float2 invSize) {
    float2 samplePosition = uv * size;
    float2 texPos1 = floor(samplePosition - 0.5) + 0.5;
    float2 f = samplePosition - texPos1;

    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);

    float2 w12 = w1 + w2;
    float2 offset12 = w2 / w12;

    float2 texPos0 = (texPos1 - 1.0) * invSize;
    float2 texPos3 = (texPos1 + 2.0) * invSize;
    float2 texPos12 = (texPos1 + offset12) * invSize;

    float3 result = float3(0.0);
    result += source.sample(kLinearClamp, float2(texPos0.x, texPos0.y)).rgb * w0.x * w0.y;
    result += source.sample(kLinearClamp, float2(texPos12.x, texPos0.y)).rgb * w12.x * w0.y;
    result += source.sample(kLinearClamp, float2(texPos3.x, texPos0.y)).rgb * w3.x * w0.y;

    result += source.sample(kLinearClamp, float2(texPos0.x, texPos12.y)).rgb * w0.x * w12.y;
    result += source.sample(kLinearClamp, float2(texPos12.x, texPos12.y)).rgb * w12.x * w12.y;
    result += source.sample(kLinearClamp, float2(texPos3.x, texPos12.y)).rgb * w3.x * w12.y;

    result += source.sample(kLinearClamp, float2(texPos0.x, texPos3.y)).rgb * w0.x * w3.y;
    result += source.sample(kLinearClamp, float2(texPos12.x, texPos3.y)).rgb * w12.x * w3.y;
    result += source.sample(kLinearClamp, float2(texPos3.x, texPos3.y)).rgb * w3.x * w3.y;

    // the negative lobes ring past the local signal (dark halos round bright hud text, overshoot that
    // the pq eotf then blows up into visible fringes). clamp to the envelope of the 4 texels the sample
    // actually sits between, which keeps the sharpness but kills the ringing
    int2 maxTexel = int2(size) - 1;
    int2 base = int2(floor(samplePosition - 0.5));
    float3 t00 = source.read(uint2(clamp(base, int2(0), maxTexel))).rgb;
    float3 t10 = source.read(uint2(clamp(base + int2(1, 0), int2(0), maxTexel))).rgb;
    float3 t01 = source.read(uint2(clamp(base + int2(0, 1), int2(0), maxTexel))).rgb;
    float3 t11 = source.read(uint2(clamp(base + int2(1, 1), int2(0), maxTexel))).rgb;
    float3 low = min(min(t00, t10), min(t01, t11));
    float3 high = max(max(t00, t10), max(t01, t11));
    return clamp(result, low, high);
}

// 4 bilinear taps spread over one output pixel's footprint == a 16 texel box at 2:1, so real downscales
// stop aliasing + shimmering the way a single bilinear tap does
static float3 sampleSupersampled(texture2d<float> source, float2 uv, float2 viewportSize) {
    float2 quarter = 0.25 / max(viewportSize, float2(1.0));
    float3 sum = source.sample(kLinearClamp, uv + float2(-quarter.x, -quarter.y)).rgb;
    sum += source.sample(kLinearClamp, uv + float2(quarter.x, -quarter.y)).rgb;
    sum += source.sample(kLinearClamp, uv + float2(-quarter.x, quarter.y)).rgb;
    sum += source.sample(kLinearClamp, uv + float2(quarter.x, quarter.y)).rgb;
    return sum * 0.25;
}

static float3 sampleScaled(texture2d<float> source, float2 uv, constant PresentUniforms &u) {
    switch (u.flags.x) {
        case 0u:
            return sampleCatmullRom(source, uv, u.sourceSize.xy, u.sourceSize.zw);
        case 2u:
            return source.sample(kNearestClamp, uv).rgb;
        case 3u:
            return sampleSupersampled(source, uv, u.viewport.xy);
        default:
            return source.sample(kLinearClamp, uv).rgb;
    }
}

// cas-lite (amd fidelityfx cas style), adaptive so already-sharp edges don't get halos
static float3 applySharpen(texture2d<float> source, float2 uv, float3 center, constant PresentUniforms &u) {
    float sharpness = u.params.x;
    if (sharpness <= 0.001) {
        return center;
    }
    float2 texel = u.sourceSize.zw;
    float3 north = source.sample(kLinearClamp, uv + float2(0.0, -texel.y)).rgb;
    float3 south = source.sample(kLinearClamp, uv + float2(0.0, texel.y)).rgb;
    float3 east = source.sample(kLinearClamp, uv + float2(texel.x, 0.0)).rgb;
    float3 west = source.sample(kLinearClamp, uv + float2(-texel.x, 0.0)).rgb;

    float3 minimum = min(center, min(min(north, south), min(east, west)));
    float3 maximum = max(center, max(max(north, south), max(east, west)));
    float3 amplitude = sqrt(saturate(min(minimum, 1.0 - maximum) / max(maximum, 1e-4)));
    float peak = -1.0 / mix(8.0, 5.0, sharpness);
    float3 weight = amplitude * peak;
    float3 result = (center + (north + south + east + west) * weight) / (1.0 + 4.0 * weight);
    return saturate(result);
}

// non-linear signal -> absolute nits in bt.2020
static float3 signalToNits(float3 signal, constant PresentUniforms &u, bool allowBoost) {
    float paperWhite = u.luminance.x;
    float3 nits;
    if (u.modes.x == 1u) {
        nits = pqEOTF(signal);
    } else if (u.modes.x == 2u) {
        nits = hlgOOTF(hlgInverseOETF(signal), u.luminance.w);
    } else {
        float3 relative = powr(clamp(signal, 0.0, 1.0), u.params.w);
        float boost = u.params.y;
        if (allowBoost && boost > 0.0) {
            // sdr -> edr highlight expansion: everything under the knee stays put, highlights stretch
            // into (up to) 60% of the spare headroom along a smooth quadratic (EDR.sdrBoostHeadroomShare,
            // which is also what EDR.sdrPeakNits budgets for, keep them in sync)
            float3 weights = u.modes.y == 0u ? kLuma709 : kLuma2020;
            float luma = dot(relative, weights);
            float knee = 0.6;
            if (luma > knee) {
                float t = (luma - knee) / (1.0 - knee);
                float spare = max(u.luminance.y / paperWhite - 1.0, 0.0);
                float extra = t * t * boost * spare * 0.6;
                relative *= (luma + extra) / luma;
            }
        }
        nits = relative * paperWhite;
    }
    if (u.modes.y == 0u) {
        nits = kBT709ToBT2020 * nits;
    }
    return max(nits, 0.0);
}

static float3 falseColor(float3 nits, float paperWhite) {
    float y = dot(nits, kLuma2020);
    float3 band;
    float lo;
    float hi;
    if (y < 100.0) {
        // under 100 nits: plain grey ramp so the "normal" picture stays readable
        float g = 0.08 + 0.5 * pqInverseEOTF1(y) / pqInverseEOTF1(100.0);
        return float3(g) * paperWhite;
    } else if (y < 200.0) {
        band = float3(0.15, 0.45, 1.0); lo = 100.0; hi = 200.0;
    } else if (y < 400.0) {
        band = float3(0.2, 0.9, 0.35); lo = 200.0; hi = 400.0;
    } else if (y < 1000.0) {
        band = float3(1.0, 0.85, 0.1); lo = 400.0; hi = 1000.0;
    } else if (y < 4000.0) {
        band = float3(1.0, 0.2, 0.15); lo = 1000.0; hi = 4000.0;
    } else {
        band = float3(1.0, 0.25, 1.0); lo = 4000.0; hi = 10000.0;
    }
    float t = saturate((pqInverseEOTF1(y) - pqInverseEOTF1(lo)) / max(pqInverseEOTF1(hi) - pqInverseEOTF1(lo), 1e-4));
    return band * (0.55 + 0.4 * t) * paperWhite;
}

fragment float4 presentFragment(VertexOut in [[stage_in]],
                                texture2d<float> source [[texture(0)]],
                                constant PresentUniforms &u [[buffer(0)]]) {
    float2 uv = in.uv;
    float paperWhite = u.luminance.x;
    float targetPeak = u.luminance.y;
    float sourcePeak = u.luminance.z;
    uint output = u.modes.z;
    bool snapshot = output >= 2u;

    float3 signal = sampleScaled(source, uv, u);
    signal = applySharpen(source, uv, signal, u);

    // the liquid portal, only mid sweep on the live output (never a snapshot, never w/o window geometry).
    // at rest every portal vector is 0, the branch is skipped + this is the exact plain present path
    bool portalActive = !snapshot && u.portal.x > 0.0001 && u.portal.x < 0.9999
                     && u.portalGeom.x > 1.0 && u.portalGeom.y > 1.0;
    float portalEnv = 0.0;
    float3 portalNormal = float3(0.0, 0.0, 1.0);
    float portalPhi = 0.0;
    float portalCurve = 0.0;
    if (portalActive) {
        // framebuffer pixel (full drawable, origin top left, pixel centres) -> window point, the exact
        // space the swiftui darkroom evaluates the same field in
        float backing = max(u.portal.z, 1.0);
        float2 posPt = in.position.xy / backing;
        float2 window = u.portalGeom.xy;
        float2 emblem = u.portalGeom.zw;
        float p = clamp(u.portal.x, 0.0, 1.0);
        float tw = fmod(max(u.portal.y, 0.0), portal::PORTAL_WRAP);
        portalEnv = max(sin(M_PI_F * p), 0.0);
        float minDim = max(min(window.x, window.y), 1.0);
        float R = p * (portal::portalCornerDistance(emblem, window) + 96.0) - 32.0;
        portal::PortalSurface surf = portal::portalSurface(posPt, emblem, tw, portalEnv, R, minDim, 36.0);
        portalNormal = surf.normal;
        portalPhi = surf.phi;
        portalCurve = surf.causticCurve;

        // closed form snell refraction thru the liquid, one ray per primary (rgb dispersion). pt -> uv:
        // the viewport spans uv 0..1 in drawable px
        float refractMix = smoothstep(0.002, 0.025, length(surf.normal.xy));
        if (refractMix > 0.0) {
            float depthPt = 58.0 + 36.0 * max(surf.height, 0.0);
            float2 toUV = backing / max(u.viewport.xy, float2(1.0));
            float2 lo = 0.5 * u.sourceSize.zw;
            float2 hi = 1.0 - lo;
            float2 uvR = clamp(uv + portal::snellOffsetPt(surf.normal, depthPt, 0.7576) * toUV, lo, hi);
            float2 uvG = clamp(uv + portal::snellOffsetPt(surf.normal, depthPt, 0.7194) * toUV, lo, hi);
            float2 uvB = clamp(uv + portal::snellOffsetPt(surf.normal, depthPt, 0.6757) * toUV, lo, hi);
            float3 refracted = float3(source.sample(kLinearClamp, uvR).r,
                                      source.sample(kLinearClamp, uvG).g,
                                      source.sample(kLinearClamp, uvB).b);
            signal = mix(signal, refracted, refractMix);
        }
    }

    // split compare: left of the divider previews the same frame squeezed into plain sdr
    bool sdrSide = !snapshot && u.flags.z != 0u && uv.x < u.params.z;
    float3 nits = signalToNits(signal, u, !sdrSide);

    float3 shown;
    if (!snapshot && u.flags.y != 0u) {
        shown = falseColor(nits, paperWhite);
    } else if (snapshot) {
        shown = nits;
    } else if (sdrSide) {
        if (u.modes.x == 0u) {
            // sdr content is already sdr: unboosted white *is* paper white, nothing to roll off
            shown = min(nits, float3(paperWhite));
        } else {
            // hdr squeezed into a plain sdr display (paper white == peak) from its effective peak
            shown = min(toneMapNits(nits, sourcePeak, paperWhite, 0u), float3(paperWhite));
        }
    } else if (output == 1u) {
        // native pq: the compositor tone maps using the CAEDRMetadata, don't double dip
        shown = nits;
    } else {
        shown = toneMapNits(nits, sourcePeak, targetPeak, u.modes.w);
    }

    if (portalActive) {
        // in absolute bt.2020 nits, after the roll-off, so it reads the same on linear edr + native pq:
        // caustic focusing on convex crests, the picture surfacing from its dim just behind the front, a
        // faint back lit shadow on flanks turned from the key
        float caustic = 1.0 + clamp(portalCurve * 160.0, -0.18, 0.42) * portalEnv;
        float emergence = 1.0 - 0.24 * clamp(u.portal.w, 0.0, 1.0) * smoothstep(-90.0, 20.0, portalPhi);
        float shadowFlank = saturate(-dot(portalNormal.xy, portal::PORTAL_KEY_DIR) * 2.5) * portalEnv;
        shown *= caustic * emergence * (1.0 - 0.16 * shadowFlank);

        // dual softbox ggx reflections + schlick fresnel in true hdr nits: gleams up to 2.6x paper white
        // (inside the display's headroom) on wet curved crests, exactly 0 on flat glass
        float wet = saturate(length(portalNormal.xy) * 4.5) * portalEnv;
        float fresnelGain = portal::portalSchlick(portalNormal.z) / portal::PORTAL_F0;
        float key = portal::portalSoftbox(portalNormal, portal::PORTAL_KEY_H, 0.14, 0.24);
        float rim = portal::portalSoftbox(portalNormal, portal::PORTAL_RIM_H, 0.16, 0.28);
        float specPeak = min(paperWhite * 2.6, max(targetPeak * 0.85, paperWhite));
        shown += (kPortalKeyTint * key + kPortalRimTint * (0.55 * rim)) * (specPeak * wet * fresnelGain);
        if (output == 0u) {
            shown = min(shown, float3(max(targetPeak, paperWhite)));
        }
    }

    if (!snapshot && u.flags.z != 0u) {
        float distancePx = abs(uv.x - u.params.z) * u.viewport.x;
        if (distancePx < 1.25) {
            shown = float3(paperWhite);
        }
    }

    float3 encodedPQ = pqInverseEOTF(shown);
    if (!snapshot) {
        // +-0.5 lsb triangular-ish dither at 10 bit pq so the compositor's own quantization can't band
        float n = interleavedGradientNoise(in.position.xy, u.flags.w) + interleavedGradientNoise(in.position.yx + 3.7, u.flags.w) - 1.0;
        encodedPQ = clamp(encodedPQ + n * (0.5 / 1023.0), 0.0, 1.0);
    }

    if (output == 1u || output == 2u) {
        return float4(encodedPQ, 1.0);
    }
    float3 dithered = snapshot ? shown : pqEOTF(encodedPQ);
    return float4(dithered / paperWhite, 1.0);
}
