// Core Image kernels for colour grading. Built with the Core Image flags (see EffectKernels.metal) into the app's
// default.metallib, which ColorGradeRenderer loads. Each follows the reference in Core/Sources/EditorCore/
// ColorGrade.swift, on display colours (Rec. 709 encoded): ColorGradeRenderer converts the picture into that space
// before these run and back after.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

#include "GradeMath.h"

// LumetriTone.swift, before match and LUT. weights: highlights, shadows, whites, blacks.
float4 gradeTone(sample_t s, float4 weights) {
    if (s.a <= 0.0) return s;
    float y = clamp(gradeLuma(s.rgb / s.a), 0.0, 1.0);
    float4 ranges = float4(gradeRamp(y, 0.4, 1.0), 1.0 - gradeRamp(y, 0.0, 0.6),
                           gradeRamp(y, 0.75, 1.0), 1.0 - gradeRamp(y, 0.0, 0.25));
    return float4(s.rgb + dot(weights, ranges) * s.a, s.a);
}

// The tint vectors include strength and have zero luma. controls: vibrance, fade, pivot.
float4 gradeCreative(sample_t s, float3 controls, float3 shadows, float3 highlights) {
    if (s.a <= 0.0) return s;
    float3 c = s.rgb / s.a;
    float y = gradeLuma(c);
    c = y + (c - y) * max(0.0, 1.0 + controls.x * (1.0 - gradeHueSat(c).y));
    c += (0.12 - 0.18 * c) * controls.y;
    y = clamp(gradeLuma(c), 0.0, 1.0);
    c += shadows * (1.0 - gradeRamp(y, 0.0, controls.z))
       + highlights * gradeRamp(y, controls.z - 1.0, 1.0);
    return float4(c * s.a, s.a);
}

// Five taps, one pixel of padding. Normalize by coverage so a cutout gets no dark halo.
float4 gradeDetail(sampler src, float amount, destination dest) {
    float2 p = dest.coord();
    float4 s = src.sample(src.transform(p));
    if (s.a <= 0.0) return s;
    float4 sum = 4.0 * s + src.sample(src.transform(p + float2(1.0, 0.0)))
                         + src.sample(src.transform(p - float2(1.0, 0.0)))
                         + src.sample(src.transform(p + float2(0.0, 1.0)))
                         + src.sample(src.transform(p - float2(0.0, 1.0)));
    return float4(s.rgb + amount * (s.rgb - sum.rgb * (s.a / sum.a)), s.a);
}

// geometry: centre, distance scale. shape: power, inner radius, outer radius, signed amount.
float4 gradeVignette(sampler src, float4 geometry, float4 shape, destination dest) {
    float4 s = src.sample(src.coord());
    float2 q = abs(dest.coord() - geometry.xy) * geometry.zw;
    float d = length(q);
    if (shape.x > 2.0) d = pow(pow(q.x, shape.x) + pow(q.y, shape.x), 1.0 / shape.x);
    float m = gradeRamp(d, shape.y, shape.z) * shape.w;
    return float4(s.rgb * (1.0 - abs(m)) + s.a * max(0.0, m), s.a);
}

// Colour wheels. Each wheel is (red, green, blue, luma) pushes; per channel x·(1 + gain), then + lift·(1 − x),
// then x^(2^−gamma), the sign kept for values below 0.
float4 gradeWheels(sample_t s, float4 lift, float4 gamma, float4 gain) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 c = s.rgb / s.a;
    float3 l = lift.rgb + lift.a;
    float3 g = gain.rgb + gain.a;
    float3 e = exp2(-(gamma.rgb + gamma.a));
    c = c * (1.0 + g);
    c = c + l * (1.0 - c);
    c = sign(c) * pow(abs(c), e);
    return float4(c * s.a, s.a);
}

// All colour curves read the same hue, luma and saturation after the luma and RGB corrections.
// levels stores luma, luma vs saturation and saturation vs saturation. hue stores saturation,
// rotation and brightness, repeating its first sample at the end for interpolation across red.
float4 gradeCurves(sampler src, sampler tone, sampler levels, sampler hue, float4 channels, float3 on,
                   destination dest) {
    float4 s = src.sample(src.coord());
    if (s.a <= 0.0) return s;
    float3 c = s.rgb / s.a;
    if (channels.x > 0.5) {
        float y = gradeLuma(c);
        float x = clamp(y, 0.0, 1.0) * 255.0 + 0.5;
        c += levels.sample(levels.transform(float2(x, 0.5))).r - y;
    }
    float3 k = clamp(c, float3(0.0), float3(1.0)) * 255.0 + 0.5;
    if (channels.y > 0.5) c.r = tone.sample(tone.transform(float2(k.r, 0.5))).r;
    if (channels.z > 0.5) c.g = tone.sample(tone.transform(float2(k.g, 0.5))).g;
    if (channels.w > 0.5) c.b = tone.sample(tone.transform(float2(k.b, 0.5))).b;
    if (on.x > 0.5 || on.y > 0.5 || on.z > 0.5) {
        float2 hs = gradeHueSat(c);
        float sat = clamp(hs.y, 0.0, 1.0);
        float y = gradeLuma(c);
        float3 adjustments = float3(1.0);
        if (on.x > 0.5) {
            float h = hs.x / 360.0 * 256.0 + 0.5;
            adjustments = hue.sample(hue.transform(float2(h, 0.5))).rgb;
        }
        float scale = adjustments.r;
        if (on.y > 0.5) {
            float x = clamp(y, 0.0, 1.0) * 255.0 + 0.5;
            scale *= levels.sample(levels.transform(float2(x, 0.5))).g;
        }
        if (on.z > 0.5) {
            scale *= levels.sample(levels.transform(float2(sat * 255.0 + 0.5, 0.5))).b;
        }
        if (scale != 1.0) c = y + (c - y) * scale;
        if (adjustments.g != 1.0) {
            float angle = (adjustments.g - 1.0) * 3.141592653589793;
            c = gradeTurn(c, float2(cos(angle), sin(angle)));
        }
        c += (adjustments.b - 1.0) * 0.5 * sat;
    }
    return float4(c * s.a, s.a);
}

// `a` mixed towards `b` by t (the creative look's intensity).
float4 gradeMix(sample_t a, sample_t b, float t) {
    return mix(a, b, t);
}

}
}
