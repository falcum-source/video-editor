// Core Image kernels for colour grading. Built with the Core Image flags (see EffectKernels.metal) into the app's
// default.metallib, which ColorGradeRenderer loads. Each follows the reference in Core/Sources/EditorCore/
// ColorGrade.swift, on display colours (Rec. 709 encoded): ColorGradeRenderer converts the picture into that space
// before these run and back after.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

static float gradeLuma(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// 0 at or below a, 1 at or above b, smooth between; a step at a when the two meet.
static float gradeRamp(float x, float a, float b) {
    if (b <= a) {
        return x >= a ? 1.0 : 0.0;
    }
    float t = clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// Hue in degrees 0..<360 and saturation (HSV).
static float2 gradeHueSat(float3 c) {
    float hi = max(c.r, max(c.g, c.b));
    float lo = min(c.r, min(c.g, c.b));
    float delta = hi - lo;
    float hue = 0.0;
    if (delta > 0.0) {
        if (hi == c.r) {
            hue = fmod((c.g - c.b) / delta + 6.0, 6.0);
        } else if (hi == c.g) {
            hue = (c.b - c.r) / delta + 2.0;
        } else {
            hue = (c.r - c.g) / delta + 4.0;
        }
        hue *= 60.0;
    }
    return float2(hue, hi > 0.0 ? delta / hi : 0.0);
}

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

// Curves from two 256 × 1 tables: `tone` holds the red, green and blue curves; `extra` the luma curve (r) and hue
// vs saturation (g, entry i for hue i / 256, wrapping). `on` says which parts are used: luma, channels, hue.
float4 gradeCurves(sampler src, sampler tone, sampler extra, float3 on, destination dest) {
    float4 s = src.sample(src.coord());
    if (s.a <= 0.0) {
        return s;
    }
    float3 c = s.rgb / s.a;
    if (on.x > 0.5) {
        float y = gradeLuma(c);
        float yc = clamp(y, 0.0, 1.0);
        float curved = extra.sample(extra.transform(float2(yc * 255.0 + 0.5, 0.5))).r;
        c += curved - y;
    }
    if (on.y > 0.5) {
        float3 k = clamp(c, float3(0.0), float3(1.0)) * 255.0 + 0.5;
        c = float3(tone.sample(tone.transform(float2(k.r, 0.5))).r,
                   tone.sample(tone.transform(float2(k.g, 0.5))).g,
                   tone.sample(tone.transform(float2(k.b, 0.5))).b);
    }
    if (on.z > 0.5) {
        float h = gradeHueSat(c).x / 360.0 * 256.0;
        float i0 = floor(h);
        float f = h - i0;
        float i1 = i0 + 1.0 >= 256.0 ? 0.0 : i0 + 1.0;
        float a = extra.sample(extra.transform(float2(i0 + 0.5, 0.5))).g;
        float b = extra.sample(extra.transform(float2(i1 + 0.5, 0.5))).g;
        float y = gradeLuma(c);
        c = y + (c - y) * mix(a, b, f);
    }
    return float4(c * s.a, s.a);
}

// HSL secondary. hueSel: centre, range, softness (degrees); satSel and lumaSel: low, high, softness. turn: cos and
// sin of the hue shift; adjust: saturation, brightness. flags: invert, show mask.
float4 gradeSecondary(sample_t s, float3 hueSel, float3 satSel, float3 lumaSel, float2 turn, float2 adjust,
                      float2 flags) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 c = s.rgb / s.a;
    float2 hs = gradeHueSat(c);
    float d = fmod(abs(hs.x - hueSel.x), 360.0);
    d = min(d, 360.0 - d);
    float mh = 1.0 - gradeRamp(d, hueSel.y, hueSel.y + hueSel.z);
    float ms = gradeRamp(hs.y, satSel.x - satSel.z, satSel.x) * (1.0 - gradeRamp(hs.y, satSel.y, satSel.y + satSel.z));
    float y = gradeLuma(c);
    float ml = gradeRamp(y, lumaSel.x - lumaSel.z, lumaSel.x) * (1.0 - gradeRamp(y, lumaSel.y, lumaSel.y + lumaSel.z));
    float m = mh * ms * ml;
    if (flags.x > 0.5) {
        m = 1.0 - m;
    }
    float3 out;
    if (flags.y > 0.5) {
        out = y + (c - y) * m;
    } else {
        // Rodrigues' rotation about the grey axis.
        float k = 1.0 / 3.0;
        float r3 = sqrt(k);
        float ca = turn.x;
        float sa = turn.y;
        float3 m0 = float3(ca + (1.0 - ca) * k, k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa);
        float3 m1 = float3(k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca), k * (1.0 - ca) - r3 * sa);
        float3 m2 = float3(k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca));
        float3 t = float3(dot(m0, c), dot(m1, c), dot(m2, c));
        float y2 = gradeLuma(t);
        t = y2 + (t - y2) * adjust.x + adjust.y;
        out = mix(c, t, m);
    }
    return float4(out * s.a, s.a);
}

// `a` mixed towards `b` by t (the creative look's intensity).
float4 gradeMix(sample_t a, sample_t b, float t) {
    return mix(a, b, t);
}

}
}
