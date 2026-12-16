// Linear, premultiplied samples. Core Image puts the first pixel centre at
// (0.5, 0.5), so a change of level needs just the ratio of the two sizes.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

static float radiantLuma(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// Threshold, knee, luminance-only switch, first-level switch. Extract
// highlights after each bilinear read, before combining the thirteen taps.
static float3 radiantBright(float4 p, float4 options) {
    if (options.w < 0.5) return p.rgb;
    if (p.a <= 0.0) return float3(0.0);
    float3 c = p.rgb / p.a;
    bool grey = options.z >= 0.5;
    float b = grey ? radiantLuma(c) : max(c.r, max(c.g, c.b));
    if (b <= 0.00001) return float3(0.0);
    float t = options.x, k = options.y;
    float s = clamp(b - t + k, 0.0, 2.0 * k);
    float soft = k > 0.0 ? s * s / (4.0 * k) : 0.0;
    float kept = max(soft, b - t) / b;
    return (grey ? float3(b) : max(c, float3(0.0))) * (kept * p.a);
}

float4 radiantHalve(sampler src, float2 ratio, float4 options, float weight, destination dest) {
    float2 p = dest.coord() * ratio;
    #define RADIANT_TAP(x, y) radiantBright(src.sample(src.transform(p + float2(x, y))), options)
    float3 centre = RADIANT_TAP(0, 0);
    float3 inner = RADIANT_TAP(-1, -1) + RADIANT_TAP(1, -1) + RADIANT_TAP(-1, 1) + RADIANT_TAP(1, 1);
    float3 outer = RADIANT_TAP(-2, -2) + RADIANT_TAP(2, -2) + RADIANT_TAP(-2, 2) + RADIANT_TAP(2, 2);
    float3 edges = RADIANT_TAP(0, -2) + RADIANT_TAP(0, 2) + RADIANT_TAP(-2, 0) + RADIANT_TAP(2, 0);
    #undef RADIANT_TAP
    // The light carries no coverage. Only the last level is weighted on
    // the way down. All other levels feed the next one at full strength.
    return float4(((centre + inner) * 0.125 + outer * 0.03125 + edges * 0.0625) * weight, 0.0);
}

float4 radiantExpand(sampler level, sampler smaller, float2 ratio, float weight, destination dest) {
    float2 p = dest.coord() * ratio;
    #define RADIANT_UP(x, y) smaller.sample(smaller.transform(p + float2(x, y))).rgb
    float3 corners = RADIANT_UP(-1, -1) + RADIANT_UP(1, -1) + RADIANT_UP(-1, 1) + RADIANT_UP(1, 1);
    float3 edges = RADIANT_UP(0, -1) + RADIANT_UP(0, 1) + RADIANT_UP(-1, 0) + RADIANT_UP(1, 0);
    float3 up = (corners + 2.0 * edges + 4.0 * RADIANT_UP(0, 0)) * 0.0625;
    #undef RADIANT_UP
    return float4(up + weight * level.sample(level.transform(dest.coord())).rgb, 0.0);
}

// geometry = scale and centre in level one. light = gain, saturation,
// chromatic aberration, glow-only switch. tint.a is the tint amount.
float4 radiantCompose(sampler picture, sampler glow, float4 geometry, float4 light,
                      float4 tint, float screen, destination dest) {
    float2 p = dest.coord() * geometry.xy;
    float3 g = glow.sample(glow.transform(p)).rgb;
    if (light.z > 0.0) {
        float2 offset = (p - geometry.zw) * (0.05 * light.z);
        g.r = glow.sample(glow.transform(p - offset)).r;
        g.b = glow.sample(glow.transform(p + offset)).b;
    }
    g *= light.x;
    float y = radiantLuma(g);
    g = y + (g - y) * light.y;
    if (tint.a > 0.0) {
        g = mix(g, tint.rgb * (y / max(0.00001, radiantLuma(tint.rgb))), tint.a);
    }
    g = max(g, float3(0.0));
    if (light.w >= 0.5) return float4(g, 1.0);
    float4 base = picture.sample(picture.transform(dest.coord()));
    float alpha = max(base.a, min(1.0, max(g.r, max(g.g, g.b))));
    if (screen >= 0.5) g *= 1.0 - min(base.rgb, float3(1.0));
    return float4(base.rgb + g, alpha);
}

}
}
