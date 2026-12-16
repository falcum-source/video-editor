// Core Image kernels for HDR (HDRRenderer.swift). They follow the reference in Core/Sources/EditorCore/HDR.swift
// (`HDRMath`, `HDRToneMapping`): linear light in BT.2020 where 1.0 is reference white (203 nits), HLG shown as on a
// 1000-nit display. Built with the Core Image flags into the app's default.metallib (see EffectKernels.metal).
#include <CoreImage/CoreImage.h>

// Plain macros rather than constants, so nothing here is a symbol of its own in the linked library.
#define hdrReferenceWhite (203.0)
#define hdrHLGPeak (1000.0)
#define hdrLuma2020 (float3(0.2627, 0.6780, 0.0593))

// PQ (SMPTE ST 2084)
#define pqM1 (2610.0 / 16384.0)
#define pqM2 (2523.0 / 4096.0 * 128.0)
#define pqC1 (3424.0 / 4096.0)
#define pqC2 (2413.0 / 4096.0 * 32.0)
#define pqC3 (2392.0 / 4096.0 * 32.0)

// HLG (BT.2100)
#define hlgA (0.17883277)
#define hlgB (0.28466892)
#define hlgC (0.55991073)

extern "C" {
namespace coreimage {

static float3 hdrPQToNits(float3 e) {
    float3 p = pow(clamp(e, float3(0.0), float3(1.0)), float3(1.0 / pqM2));
    return 10000.0 * pow(max(p - pqC1, float3(0.0)) / (pqC2 - pqC3 * p), float3(1.0 / pqM1));
}

static float3 hdrNitsToPQ(float3 nits) {
    float3 y = clamp(nits / 10000.0, float3(0.0), float3(1.0));
    float3 p = pow(y, float3(pqM1));
    return pow((pqC1 + pqC2 * p) / (1.0 + pqC3 * p), float3(pqM2));
}

static float hdrHLGInverseOETF(float v) {
    float x = max(v, 0.0);
    return x <= 0.5 ? x * x / 3.0 : (exp((x - hlgC) / hlgA) + hlgB) / 12.0;
}

static float hdrHLGOETF(float e) {
    float x = max(e, 0.0);
    return x <= 1.0 / 12.0 ? sqrt(3.0 * x) : hlgA * log(12.0 * x - hlgB) + hlgC;
}

// Core Image has already applied the buffer's YCbCr matrix. With
// colour management disabled for HDR it does not change RGB primaries.
// D65 RGB -> XYZ -> BT.2020, applied in linear light. Keep negative
// components (P3 red) and highlights until the output transform.
static float3 hdrTo2020(float3 v, float primaries) {
    if (primaries < 0.5) { return v; }
    if (primaries < 1.5) { // Display P3
        return float3(dot(v, float3( 0.75383303, 0.19859737, 0.04756960)),
                      dot(v, float3( 0.04574385, 0.94177722, 0.01247893)),
                      dot(v, float3(-0.00121034, 0.01760172, 0.98360862)));
    }
    // BT.709
    return float3(dot(v, float3(0.62740390, 0.32928304, 0.04331307)),
                  dot(v, float3(0.06909729, 0.91954040, 0.01136232)),
                  dot(v, float3(0.01639144, 0.08801331, 0.89559525)));
}

// HLG or PQ values (nonlinear: the picture was read with no colour space) to linear light relative to
// reference white. transfer: 1 HLG, 2 PQ.
float4 hdrDecode(sample_t s, float transfer, float primaries) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 v = s.rgb / s.a;
    float3 l;
    if (transfer < 1.5) {
        float3 e = float3(hdrHLGInverseOETF(v.r), hdrHLGInverseOETF(v.g), hdrHLGInverseOETF(v.b));
        // BT.2020 luma now represents the scene in its original gamut.
        e = hdrTo2020(e, primaries);
        float ys = max(dot(e, hdrLuma2020), 0.0);
        l = e * (hdrHLGPeak * pow(ys, 0.2) / hdrReferenceWhite);
    } else {
        l = hdrTo2020(hdrPQToNits(v), primaries) / hdrReferenceWhite;
    }
    return float4(l * s.a, s.a);
}

// Linear light relative to reference white (BT.2020) to HLG or PQ values. transfer: 1 HLG, 2 PQ.
float4 hdrEncode(sample_t s, float transfer) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 nits = max(s.rgb / s.a, float3(0.0)) * hdrReferenceWhite;
    float3 v;
    if (transfer < 1.5) {
        float yd = dot(nits, hdrLuma2020);
        if (yd <= 0.0) {
            v = float3(0.0);
        } else {
            float ys = pow(yd / hdrHLGPeak, 1.0 / 1.2);
            float k = hdrHLGPeak * pow(ys, 0.2);
            float3 e = min(nits / k, float3(1.0));
            v = float3(hdrHLGOETF(e.r), hdrHLGOETF(e.g), hdrHLGOETF(e.b));
        }
    } else {
        v = hdrNitsToPQ(nits);
    }
    return float4(clamp(v, float3(0.0), float3(1.0)) * s.a, s.a);
}

// HDRToneMapping.curve on the brightest component, so hue and saturation stay. knee >= 1: cut off at white.
float4 hdrToneMap(sample_t s, float knee) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 c = max(s.rgb / s.a, float3(0.0));
    float m = max(c.r, max(c.g, c.b));
    if (m <= knee || m <= 0.0) {
        return float4(c * s.a, s.a);
    }
    float y = knee >= 1.0 ? 1.0 : knee + (1.0 - knee) * (1.0 - exp(-(m - knee) / (1.0 - knee)));
    return float4(c * (y / m) * s.a, s.a);
}

// The part of a picture up to reference white, for grading in an HDR project (HDRMath.gradeKeepingHighlights).
float4 hdrClampToWhite(sample_t s) {
    if (s.a <= 0.0) {
        return s;
    }
    return float4(clamp(s.rgb / s.a, float3(0.0), float3(1.0)) * s.a, s.a);
}

// The graded picture with what the original had above reference white added back.
float4 hdrCarryHighlights(sample_t graded, sample_t original) {
    if (original.a <= 0.0 || graded.a <= 0.0) {
        return graded;
    }
    float3 over = max(original.rgb / original.a - 1.0, float3(0.0));
    return float4((graded.rgb / graded.a + over) * graded.a, graded.a);
}

}
}
