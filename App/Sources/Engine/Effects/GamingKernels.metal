// Core Image kernels for the gaming effects and transitions (GamingEffectRenderer.swift, TransitionRenderer.swift).
// Built with the Core Image flags into the app's default.metallib, like EffectKernels.metal. Pictures are
// premultiplied; `extent` arguments are x, y, width, height of the picture (Core Image's y points up). Randomness
// comes from `seed` arguments worked out from the media's time, so preview and export draw the same frame.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

static float hash21(float2 p, float seed) {
    return fract(sin(dot(p, float2(127.1, 311.7)) + seed * 74.7) * 43758.5453);
}

// Red one way, blue the other.
float4 rgbSplit(sampler src, float2 offset, destination dest) {
    float2 p = dest.coord();
    float4 r = src.sample(src.transform(p + offset));
    float4 g = src.sample(src.transform(p));
    float4 b = src.sample(src.transform(p - offset));
    float a = max(g.a, max(r.a, b.a));
    return float4(r.r, g.g, b.b, a);
}

// Blocks pushed out of place, rows of the picture slid sideways and the colours pulled apart. `seed` changes at
// the glitch's rate; `intensity` 0 leaves the picture as it is.
float4 glitch(sampler src, float seed, float intensity, float block, float blockShift, float sliceShift,
              float jitter, float4 extent, destination dest) {
    float2 p = dest.coord();
    float2 q = p - extent.xy;
    // Slices: bands of rows of a height that changes with the seed, some of them slid sideways.
    float bandHeight = max(4.0, extent.w * mix(0.02, 0.12, hash21(float2(3.0, 1.0), seed)));
    float band = floor(q.y / bandHeight);
    float slid = step(1.0 - intensity * 0.55, hash21(float2(band, 7.0), seed));
    p.x += (hash21(float2(band, 13.0), seed) - 0.5) * 2.0 * sliceShift * slid;
    // Blocks: a few squares show another part of the picture.
    float2 cell = floor(q / max(block, 1.0));
    float moved = step(1.0 - intensity * 0.3, hash21(cell, seed + 3.1));
    float2 shift = float2(hash21(cell + 17.0, seed), hash21(cell + 29.0, seed)) - 0.5;
    p += shift * 2.0 * blockShift * moved;
    // Colours pulled apart sideways, more in the moved parts.
    float j = jitter * intensity * (0.4 + 0.6 * max(slid, moved));
    float jx = (hash21(float2(band, 41.0), seed) - 0.5) * 2.0 * j;
    float4 r = src.sample(src.transform(p + float2(jx, 0.0)));
    float4 g = src.sample(src.transform(p));
    float4 b = src.sample(src.transform(p - float2(jx, 0.0)));
    return float4(r.r, g.g, b.b, max(g.a, max(r.a, b.a)));
}

// An old tape: colour bleeding sideways, rows wobbling, scanlines, noise and a band of bad tracking.
float4 vhs(sampler src, float seed, float amount, float scan, float lines, float bleed, float noise, float4 extent,
           destination dest) {
    float2 p = dest.coord();
    float2 q = p - extent.xy;
    float v = q.y / max(extent.w, 1.0);
    // Rows wobble a little, more in the tracking band that rolls up the picture.
    float bandCentre = fract(seed * 0.0137);
    float inBand = 1.0 - smoothstep(0.0, 0.06, abs(v - bandCentre));
    float wobble = (hash21(float2(floor(q.y / 2.0), 3.0), seed) - 0.5) * (1.5 + 18.0 * inBand) * amount;
    p.x += wobble;
    float4 c = src.sample(src.transform(p));
    float4 r = src.sample(src.transform(p + float2(bleed, 0.0)));
    float4 b = src.sample(src.transform(p - float2(bleed, 0.0)));
    float3 colour = float3(r.r, c.g, b.b);
    // Softer, a little washed out and warm.
    float grey = dot(colour, float3(0.299, 0.587, 0.114));
    colour = mix(colour, mix(float3(grey), colour, 0.75) * float3(1.04, 1.0, 0.94), amount);
    float lineLength = max(extent.w / max(lines, 1.0), 1.0);
    float wave = 0.5 + 0.5 * cos(6.2831853 * q.y / lineLength);
    colour *= 1.0 - scan * 0.45 * wave;
    float n = (hash21(floor(q), seed) - 0.5) * noise * 0.35 + inBand * noise * 0.25 * hash21(q.yx, seed + 1.0);
    colour += n * c.a;
    float a = max(c.a, max(r.a, b.a));
    return float4(clamp(colour, float3(0.0), float3(a)), a);
}

// One half (or quarter) of the picture shown again, flipped, over the other.
float4 mirror(sampler src, float mode, float4 extent, destination dest) {
    float2 q = dest.coord() - extent.xy;
    float w = extent.z, h = extent.w;
    int m = int(mode + 0.5);
    // Core Image's y points up: "top" is the high y.
    if (m == 0 && q.x > w * 0.5) { q.x = w - q.x; }
    if (m == 1 && q.x < w * 0.5) { q.x = w - q.x; }
    if (m == 2 && q.y < h * 0.5) { q.y = h - q.y; }
    if (m == 3 && q.y > h * 0.5) { q.y = h - q.y; }
    if (m == 4) {
        if (q.x > w * 0.5) { q.x = w - q.x; }
        if (q.y < h * 0.5) { q.y = h - q.y; }
    }
    return src.sample(src.transform(q + extent.xy));
}

// Barrel (fisheye, amount above 0) or pincushion (below 0) bending around the centre; `zoom` above 1 crops in.
float4 lensDistortion(sampler src, float amount, float zoom, float4 extent, destination dest) {
    float2 centre = extent.xy + extent.zw * 0.5;
    float halfDiagonal = 0.5 * length(extent.zw);
    float2 d = (dest.coord() - centre) / halfDiagonal;
    float r2 = dot(d, d);
    float k = -amount * 0.5;
    float2 s = d * (1.0 + k * r2 + k * 0.5 * r2 * r2) / max(zoom, 0.01);
    return src.sample(src.transform(centre + s * halfDiagonal));
}

// A blur turning around a point by `angle` radians.
float4 spinBlur(sampler src, float2 centre, float angle, float taps, destination dest) {
    float2 d = dest.coord() - centre;
    int n = int(clamp(taps, 1.0, 32.0));
    float4 sum = float4(0.0);
    for (int i = 0; i < n; i++) {
        float t = (n == 1 ? 0.0 : float(i) / float(n - 1) - 0.5) * angle;
        float c = cos(t), s = sin(t);
        sum += src.sample(src.transform(centre + float2(d.x * c - d.y * s, d.x * s + d.y * c)));
    }
    return sum / float(n);
}

// The picture shown where it is brighter than the line that sweeps down from white to black as `progress` goes
// from 0 to 1.
float4 lumaReveal(sample_t s, float progress, float softness) {
    if (s.a <= 0.0) { return s; }
    float luma = dot(s.rgb / s.a, float3(0.2126, 0.7152, 0.0722));
    float edge = 1.0 - progress * (1.0 + softness);
    float shown = smoothstep(edge, edge + softness, luma);
    return s * shown;
}

// The colours turned to their opposite, `amount` of the way.
float4 invertAmount(sample_t s, float amount) {
    float3 inverted = float3(s.a) - s.rgb;
    return float4(mix(s.rgb, inverted, amount), s.a);
}

// Brighter towards white by `k` (a flash), keeping see-through parts see-through.
float4 flashKernel(sample_t s, float k) {
    float3 c = s.rgb + (float3(s.a) - s.rgb) * clamp(k * 0.6, 0.0, 1.0) + s.rgb * k * 0.4;
    return float4(min(c, float3(s.a)), s.a);
}

// Bars above and below the picture's band from `band.x` to `band.y` (y, Core Image's up).
float4 letterbox(sample_t s, float2 band, float opacity, destination dest) {
    float y = dest.coord().y;
    if (y >= band.x && y <= band.y) { return s; }
    return mix(s, float4(0.0, 0.0, 0.0, 1.0), opacity);
}

// Smooth coverage inward from the nearest edge, as in the desktop renderer.
// The half-pixel offset gives subpixel precision on animated hard edges. Unlike
// an inset and blur, a wide feather can never collapse a narrow kept rectangle.
float4 cropCoverage(sample_t s, float4 bounds, float feather, destination dest) {
    float2 p = dest.coord();
    float2 distanceToEdge = min(p - bounds.xy, bounds.zw - p);
    float d = min(distanceToEdge.x, distanceToEdge.y);
    float t = clamp((d + 0.5) / max(feather, 1.0), 0.0, 1.0);
    return s * (t * t * (3.0 - 2.0 * t));
}

// A colour where the picture is (its coverage), for an outline: `colour` is premultiplied-ready (alpha 1).
float4 tintCoverage(sample_t s, float4 colour) {
    return colour * s.a;
}

}
}
