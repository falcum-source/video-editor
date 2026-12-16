#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {
#include "GradeMath.h"

// HSLSecondary.mask in ColorGrade.swift. Both paths use the same display-space key.
static float secondaryWeight(float3 c, float3 hue, float3 sat, float3 luma, float inverted) {
    float2 hs = gradeHueSat(c);
    float d = fmod(abs(hs.x - hue.x), 360.0);
    float y = gradeLuma(c);
    float h = 1.0 - gradeRamp(min(d, 360.0f - d), hue.y, hue.y + hue.z);
    float v = gradeRamp(hs.y, sat.x - sat.z, sat.x) * (1.0 - gradeRamp(hs.y, sat.y, sat.y + sat.z));
    float l = gradeRamp(y, luma.x - luma.z, luma.x) * (1.0 - gradeRamp(y, luma.y, luma.y + luma.z));
    float m = h * v * l;
    if (inverted > 0.5) m = 1.0 - m;
    return m;
}

// HSLSecondary.apply. settings: saturation, brightness, contrast factor, preview mode.
static float3 secondaryColor(float3 c, float weight, float2 turn, float4 settings, float3 balance) {
    float m = clamp(weight, 0.0, 1.0);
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
    return result;
}

// An unblurred key needs no second branch reading the preceding corrections.
float4 secondaryPoint(sample_t s, float3 hue, float3 sat, float3 luma, float inverted,
                      float2 turn, float4 settings, float3 balance) {
    if (s.a <= 0.0) return s;
    float3 c = s.rgb / s.a;
    float m = secondaryWeight(c, hue, sat, luma, inverted);
    return float4(secondaryColor(c, m, turn, settings, balance) * s.a, s.a);
}

// For spatial keys blur only the opaque mask. Apply source alpha exactly once.
float4 secondarySelection(sample_t s, float3 hue, float3 sat, float3 luma, float inverted) {
    if (s.a <= 0.0) return float4(0.0, 0.0, 0.0, 1.0);
    float m = secondaryWeight(s.rgb / s.a, hue, sat, luma, inverted);
    return float4(m, m, m, 1.0);
}

float4 secondaryCorrection(sample_t s, sample_t mask, float2 turn, float4 settings, float3 balance) {
    if (s.a <= 0.0) return s;
    return float4(secondaryColor(s.rgb / s.a, mask.r, turn, settings, balance) * s.a, s.a);
}

}
}
