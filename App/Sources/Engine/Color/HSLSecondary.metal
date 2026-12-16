#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {
#include "GradeMath.h"

// HSLSecondary.mask in ColorGrade.swift. Keep the key opaque for the spatial blur.
// Source alpha is applied exactly once in secondaryCorrection.
float4 secondarySelection(sample_t s, float3 hue, float3 sat, float3 luma, float inverted) {
    if (s.a <= 0.0) return float4(0.0, 0.0, 0.0, 1.0);
    float3 c = s.rgb / s.a;
    float2 hs = gradeHueSat(c);
    float d = fmod(abs(hs.x - hue.x), 360.0);
    float y = gradeLuma(c);
    float h = 1.0 - gradeRamp(min(d, 360.0f - d), hue.y, hue.y + hue.z);
    float v = gradeRamp(hs.y, sat.x - sat.z, sat.x) * (1.0 - gradeRamp(hs.y, sat.y, sat.y + sat.z));
    float l = gradeRamp(y, luma.x - luma.z, luma.x) * (1.0 - gradeRamp(y, luma.y, luma.y + luma.z));
    float m = h * v * l;
    if (inverted > 0.5) m = 1.0 - m;
    return float4(m, m, m, 1.0);
}

// HSLSecondary.apply. settings: saturation, brightness, contrast factor, preview mode.
float4 secondaryCorrection(sample_t s, sample_t mask, float2 turn, float4 settings, float3 balance) {
    if (s.a <= 0.0) return s;
    float3 c = s.rgb / s.a;
    float m = clamp(mask.r, 0.0, 1.0);
    float3 result;
    if (settings.w > 2.5) {
        result = float3(m);
    } else if (settings.w > 1.5) {
        result = c * m;
    } else if (settings.w > 0.5) {
        result = mix(float3(gradeLuma(c)), c, m);
    } else {
        float3 shifted = gradeTurn(c, turn);
        float y = gradeLuma(shifted);
        float3 adjusted = y + (shifted - y) * settings.x + settings.y;
        adjusted = (adjusted - 0.5) * settings.z + 0.5 + balance;
        result = mix(c, adjusted, m);
    }
    return float4(result * s.a, s.a);
}

}
}
