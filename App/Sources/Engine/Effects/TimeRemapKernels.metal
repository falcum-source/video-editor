// Core Image kernel for smooth slow motion (TimeRemapRenderer.swift), built into default.metallib with the same
// Core Image flags as EffectKernels.metal.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// The picture `mix` of the way from frame a to frame b. `flow` holds the motion from a to b (optical flow, x and y
// in its first two channels, in rows that run down); `scale` turns it into this picture's pixels. Each pixel is
// taken from a moved back along the motion and from b moved forward, then mixed. Motion is limited to `maxLength`.
float4 flowInterpolate(sampler a, sampler b, sampler flow, float scale, float mix, float maxLength, destination dest) {
    float2 p = dest.coord();
    float2 v = flow.sample(flow.transform(p)).xy * scale;
    // Core Image's y points up.
    v.y = -v.y;
    float len = length(v);
    if (len > maxLength) {
        v *= maxLength / len;
    }
    float4 ca = a.sample(a.transform(p - v * mix));
    float4 cb = b.sample(b.transform(p + v * (1.0 - mix)));
    return ca * (1.0 - mix) + cb * mix;
}

}
}
