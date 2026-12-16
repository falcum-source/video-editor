#pragma once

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

static float3 gradeTurn(float3 c, float2 turn) {
    // Rodrigues' rotation about the grey axis.
    float k = 1.0 / 3.0;
    float r3 = sqrt(k);
    float ca = turn.x;
    float sa = turn.y;
    float3 m0 = float3(ca + (1.0 - ca) * k, k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa);
    float3 m1 = float3(k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca), k * (1.0 - ca) - r3 * sa);
    float3 m2 = float3(k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca));
    return float3(dot(m0, c), dot(m1, c), dot(m2, c));
}
