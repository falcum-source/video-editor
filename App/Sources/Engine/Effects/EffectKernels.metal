// Core Image kernels for the clip effects. Built with the Core Image flags (MTL_COMPILER_FLAGS = -fcikernel,
// MTLLINKER_FLAGS = -cikernel) into the app's default.metallib, which EffectRenderer loads.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// Motion blur of the picture's content: each pixel is averaged along its own motion during the shutter, centred on
// the pixel. `flow` holds the motion over one frame (optical flow, x and y in its first two channels, in rows that
// run down); `scale` turns it into this picture's pixels and the shutter's share of the frame.
float4 flowBlur(sampler src, sampler flow, float scale, float maxLength, float maxTaps, destination dest) {
    float2 p = dest.coord();
    float2 v = flow.sample(flow.transform(p)).xy * scale;
    // Core Image's y points up.
    v.y = -v.y;
    float len = length(v);
    if (len > maxLength) {
        v *= maxLength / len;
        len = maxLength;
    }
    int taps = int(clamp(ceil(len / 1.5), 1.0, maxTaps));
    if (taps <= 1) {
        return src.sample(src.transform(p));
    }
    float4 sum = float4(0.0);
    for (int i = 0; i < taps; i++) {
        float t = (float(i) + 0.5) / float(taps) - 0.5;
        sum += src.sample(src.transform(p + v * t));
    }
    return sum / float(taps);
}

// Green (or any colour) screen. Pixels near the key's hue become see-through; what is left near that hue is
// greyed (spill). The key's hue is in turns of the colour wheel; tolerance and softness are shares of the way to
// the opposite hue (1 = every hue).
float4 chromaKey(sample_t s, float keyHue, float tolerance, float softness, float spill) {
    if (s.a <= 0.0) {
        return s;
    }
    float3 c = s.rgb / s.a;
    float hi = max(c.r, max(c.g, c.b));
    float lo = min(c.r, min(c.g, c.b));
    float delta = hi - lo;
    float sat = hi > 0.0 ? delta / hi : 0.0;
    float hue = 0.0;
    if (delta > 0.0) {
        if (hi == c.r) {
            hue = fmod((c.g - c.b) / delta + 6.0, 6.0);
        } else if (hi == c.g) {
            hue = (c.b - c.r) / delta + 2.0;
        } else {
            hue = (c.r - c.g) / delta + 4.0;
        }
        hue /= 6.0;
    }
    float d = abs(hue - keyHue);
    d = min(d, 1.0 - d) * 2.0;
    // Greys, blacks and pale colours are never keyed, whatever their hue.
    float colourful = smoothstep(0.08, 0.25, sat) * smoothstep(0.03, 0.15, hi);
    float key = (1.0 - smoothstep(tolerance, tolerance + softness + 0.0001, d)) * colourful;
    float near = (1.0 - smoothstep(tolerance, tolerance + softness + 0.2, d)) * colourful;
    float grey = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = mix(c, float3(grey), clamp(spill * near, 0.0, 1.0));
    float a = s.a * (1.0 - key);
    return float4(c * a, a);
}

}
}
