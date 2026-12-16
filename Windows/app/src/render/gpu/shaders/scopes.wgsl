// The colour scopes of an 8-bit frame on the card (crate::scopes, `ScopeAnalysis::analyse` on the frame shrunk by
// `FramePixels::shrink`): one thread per pixel of the shrunk frame averages the block of the frame it covers, as
// the shrink does, and counts it into the scopes asked for, in whole numbers as the processor does. Only the
// counts are read back.

struct Params { v: array<vec4<f32>, 16> }

@group(0) @binding(0) var<uniform> P: Params;
// The frame (Rgba8Unorm, straight).
@group(0) @binding(1) var A: texture_2d<f32>;
@group(0) @binding(2) var unused: texture_storage_2d<rgba8unorm, write>;
// The counts: the waveform, the parade's three, the vectorscope and the histogram's four, where 7…10 say.
@group(0) @binding(3) var<storage, read_write> counts: array<atomic<u32>>;

fn pu(i: u32) -> u32 { return bitcast<u32>(P.v[i / 4u][i % 4u]); }

// The row (from the top) a value 0…255 lands on, `levels - 1` rows down to 0.
fn level(v: u32, top: u32) -> u32 { return top - (v * top + 127u) / 255u; }

// 0: frame width, 1: height, 2: shrunk width, 3: shrunk height, 4: the waveforms' rows − 1, 5: the vectorscope's
// side, 6: which scopes (1 waveform, 2 parade, 4 vectorscope, 8 histogram), 7…10: where each starts in `counts`.
@compute @workgroup_size(8, 8)
fn scopes(@builtin(global_invocation_id) id: vec3<u32>) {
    let w = pu(0u);
    let h = pu(1u);
    let sw = pu(2u);
    let sh = pu(3u);
    if (id.x >= sw || id.y >= sh) { return; }
    let x0 = id.x * w / sw;
    let x1 = max((id.x + 1u) * w / sw, x0 + 1u);
    let y0 = id.y * h / sh;
    let y1 = max((id.y + 1u) * h / sh, y0 + 1u);
    var sum = vec3<u32>(0u);
    for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
            sum += vec3<u32>(round(textureLoad(A, vec2<i32>(i32(x), i32(y)), 0).rgb * 255.0));
        }
    }
    let n = (y1 - y0) * (x1 - x0);
    let c = (sum + vec3<u32>(n / 2u)) / n;
    let r = c.r;
    let g = c.g;
    let b = c.b;
    let l = (2126u * r + 7152u * g + 722u * b + 5000u) / 10000u;
    let top = pu(4u);
    let wants = pu(6u);
    let x = id.x;
    if ((wants & 1u) != 0u) { atomicAdd(&counts[pu(7u) + level(l, top) * sw + x], 1u); }
    if ((wants & 2u) != 0u) {
        let grid = (top + 1u) * sw;
        atomicAdd(&counts[pu(8u) + level(r, top) * sw + x], 1u);
        atomicAdd(&counts[pu(8u) + grid + level(g, top) * sw + x], 1u);
        atomicAdd(&counts[pu(8u) + 2u * grid + level(b, top) * sw + x], 1u);
    }
    if ((wants & 4u) != 0u) {
        let side = pu(5u);
        let half = f32(side - 1u) / 2.0;
        let yf = f32(l) / 255.0;
        let cb = (f32(b) / 255.0 - yf) / 1.8556;
        let cr = (f32(r) / 255.0 - yf) / 1.5748;
        // Rounded half away from zero, as the processor's `round`.
        let fx = half + cb * 2.0 * half;
        let fy = half - cr * 2.0 * half;
        let vx = clamp(i32(sign(fx) * floor(abs(fx) + 0.5)), 0, i32(side) - 1);
        let vy = clamp(i32(sign(fy) * floor(abs(fy) + 0.5)), 0, i32(side) - 1);
        atomicAdd(&counts[pu(9u) + u32(vy) * side + u32(vx)], 1u);
    }
    if ((wants & 8u) != 0u) {
        let o = pu(10u);
        atomicAdd(&counts[o + r], 1u);
        atomicAdd(&counts[o + 256u + g], 1u);
        atomicAdd(&counts[o + 512u + b], 1u);
        atomicAdd(&counts[o + 768u + l], 1u);
    }
}
