// Slow motion's optical flow on the card: the same block matching, median and warp as render/flow.rs, step for
// step (the matching in whole numbers, so both find exactly the same motion).

struct Params {
    // A level of the grey pyramid, its blocks, and the smaller level's blocks (0 when this is the smallest).
    w: u32, h: u32, bw: u32, bh: u32,
    pbw: u32, pbh: u32, radius: i32, length_cost: i32,
    // The picture, the largest level's blocks, picture pixels per grey pixel, and how far between the frames.
    pw: u32, ph: u32, fbw: u32, fbh: u32,
    step: f32, mix: f32, use_field: u32, pad: u32,
}

const BLOCK: i32 = 8;

@group(0) @binding(0) var<uniform> P: Params;
@group(0) @binding(1) var<storage, read> luma_a: array<u32>;
@group(0) @binding(2) var<storage, read> luma_b: array<u32>;
@group(0) @binding(3) var<storage, read> field_in: array<vec4<i32>>;
@group(0) @binding(4) var<storage, read_write> field_out: array<vec4<i32>>;
@group(0) @binding(5) var<storage, read> pic_a: array<u32>;
@group(0) @binding(6) var<storage, read> pic_b: array<u32>;
@group(0) @binding(7) var<storage, read_write> pic_out: array<u32>;

fn grey_a(x: i32, y: i32) -> i32 {
    let cx = clamp(x, 0, i32(P.w) - 1);
    let cy = clamp(y, 0, i32(P.h) - 1);
    return i32(luma_a[u32(cy) * P.w + u32(cx)]);
}

fn grey_b(x: i32, y: i32) -> i32 {
    let cx = clamp(x, 0, i32(P.w) - 1);
    let cy = clamp(y, 0, i32(P.h) - 1);
    return i32(luma_b[u32(cy) * P.w + u32(cx)]);
}

// Each block's best match within the radius of twice the smaller level's answer. Ties: the first found.
@compute @workgroup_size(8, 8)
fn search(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= P.bw || id.y >= P.bh) { return; }
    var px = 0;
    var py = 0;
    if (P.pbw > 0u) {
        let p = field_in[min(id.y / 2u, P.pbh - 1u) * P.pbw + min(id.x / 2u, P.pbw - 1u)];
        px = p.x * 2;
        py = p.y * 2;
    }
    let x0 = i32(id.x) * BLOCK;
    let y0 = i32(id.y) * BLOCK;
    var best = vec4<i32>(0, 0, 0, 0x7fffffff);
    for (var oy = -P.radius; oy <= P.radius; oy++) {
        for (var ox = -P.radius; ox <= P.radius; ox++) {
            let dx = px + ox;
            let dy = py + oy;
            var sad = 0;
            for (var j = 0; j < BLOCK; j++) {
                for (var i = 0; i < BLOCK; i++) {
                    sad += abs(grey_a(x0 + i, y0 + j) - grey_b(x0 + i + dx, y0 + j + dy));
                }
            }
            let cost = sad + P.length_cost * (abs(dx) + abs(dy));
            if (cost < best.w) { best = vec4<i32>(dx, dy, sad, cost); }
        }
    }
    field_out[id.y * P.bw + id.x] = vec4<i32>(best.x, best.y, best.z, 0);
}

fn median9(v: array<i32, 9>) -> i32 {
    var a = v;
    for (var i = 1; i < 9; i++) {
        let x = a[i];
        var j = i - 1;
        while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
        a[j + 1] = x;
    }
    return a[4];
}

// Each block's movement the median of its 3 × 3 neighbourhood's, each way on its own.
@compute @workgroup_size(8, 8)
fn median(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= P.bw || id.y >= P.bh) { return; }
    var xs: array<i32, 9>;
    var ys: array<i32, 9>;
    var n = 0;
    for (var j = -1; j <= 1; j++) {
        for (var i = -1; i <= 1; i++) {
            let x = u32(clamp(i32(id.x) + i, 0, i32(P.bw) - 1));
            let y = u32(clamp(i32(id.y) + j, 0, i32(P.bh) - 1));
            let q = field_in[y * P.bw + x];
            xs[n] = q.x;
            ys[n] = q.y;
            n++;
        }
    }
    let c = field_in[id.y * P.bw + id.x];
    field_out[id.y * P.bw + id.x] = vec4<i32>(median9(xs), median9(ys), c.z, 0);
}

fn vector_at(x: f32, y: f32) -> vec2<f32> {
    let half = f32(BLOCK) / 2.0;
    let u = clamp(((x + 0.5) / P.step - half) / f32(BLOCK), 0.0, f32(P.fbw - 1u));
    let v = clamp(((y + 0.5) / P.step - half) / f32(BLOCK), 0.0, f32(P.fbh - 1u));
    let i0 = u32(floor(u));
    let j0 = u32(floor(v));
    let i1 = min(i0 + 1u, P.fbw - 1u);
    let j1 = min(j0 + 1u, P.fbh - 1u);
    let tu = u - f32(i0);
    let tv = v - f32(j0);
    let a = vec2<f32>(field_in[j0 * P.fbw + i0].xy);
    let b = vec2<f32>(field_in[j0 * P.fbw + i1].xy);
    let c = vec2<f32>(field_in[j1 * P.fbw + i0].xy);
    let d = vec2<f32>(field_in[j1 * P.fbw + i1].xy);
    let top = a + (b - a) * tu;
    let bottom = c + (d - c) * tu;
    return (top + (bottom - top) * tv) * P.step;
}

fn texel_a(x: u32, y: u32) -> vec4<f32> { return unpack4x8unorm(pic_a[y * P.pw + x]) * 255.0; }
fn texel_b(x: u32, y: u32) -> vec4<f32> { return unpack4x8unorm(pic_b[y * P.pw + x]) * 255.0; }

fn sample_a(px: f32, py: f32) -> vec4<f32> {
    let x = clamp(px, 0.0, f32(P.pw - 1u));
    let y = clamp(py, 0.0, f32(P.ph - 1u));
    let x0 = u32(floor(x));
    let y0 = u32(floor(y));
    let x1 = min(x0 + 1u, P.pw - 1u);
    let y1 = min(y0 + 1u, P.ph - 1u);
    let tx = x - f32(x0);
    let ty = y - f32(y0);
    let top = texel_a(x0, y0) + (texel_a(x1, y0) - texel_a(x0, y0)) * tx;
    let bottom = texel_a(x0, y1) + (texel_a(x1, y1) - texel_a(x0, y1)) * tx;
    return top + (bottom - top) * ty;
}

fn sample_b(px: f32, py: f32) -> vec4<f32> {
    let x = clamp(px, 0.0, f32(P.pw - 1u));
    let y = clamp(py, 0.0, f32(P.ph - 1u));
    let x0 = u32(floor(x));
    let y0 = u32(floor(y));
    let x1 = min(x0 + 1u, P.pw - 1u);
    let y1 = min(y0 + 1u, P.ph - 1u);
    let tx = x - f32(x0);
    let ty = y - f32(y0);
    let top = texel_b(x0, y0) + (texel_b(x1, y0) - texel_b(x0, y0)) * tx;
    let bottom = texel_b(x0, y1) + (texel_b(x1, y1) - texel_b(x0, y1)) * tx;
    return top + (bottom - top) * ty;
}

// The moment `mix` of the way from a to b: both moved along the motion (or kept still: blending), then mixed.
@compute @workgroup_size(16, 16)
fn warp(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= P.pw || id.y >= P.ph) { return; }
    var m = vec2<f32>(0.0, 0.0);
    if (P.use_field != 0u) { m = vector_at(f32(id.x), f32(id.y)); }
    let x = f32(id.x);
    let y = f32(id.y);
    let a = sample_a(x - P.mix * m.x, y - P.mix * m.y);
    let b = sample_b(x + (1.0 - P.mix) * m.x, y + (1.0 - P.mix) * m.y);
    pic_out[id.y * P.pw + id.x] = pack4x8unorm((a + (b - a) * P.mix) / 255.0);
}

// Motion blur along the movement (`render::flow::smear`): picture a smeared along the field, centred on each
// pixel. Here `mix` is the scale from the field to the shutter's travel, `use_field` the most reads and `pad` the
// longest smear (an f32's bits).
@compute @workgroup_size(16, 16)
fn smear(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= P.pw || id.y >= P.ph) { return; }
    var v = vector_at(f32(id.x), f32(id.y)) * P.mix;
    let max_len = bitcast<f32>(P.pad);
    let len = length(v);
    if (len > max_len) { v = v * (max_len / len); }
    let taps = clamp(u32(ceil(min(len, max_len) / 1.5)), 1u, max(P.use_field, 1u));
    if (taps <= 1u) { pic_out[id.y * P.pw + id.x] = pic_a[id.y * P.pw + id.x]; return; }
    var sum = vec4<f32>(0.0);
    for (var i = 0u; i < taps; i++) {
        let t = (f32(i) + 0.5) / f32(taps) - 0.5;
        sum += sample_a(f32(id.x) + v.x * t, f32(id.y) + v.y * t);
    }
    pic_out[id.y * P.pw + id.x] = pack4x8unorm(sum / f32(taps) / 255.0);
}
