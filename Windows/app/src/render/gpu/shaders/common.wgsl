// What every pass shares: the bindings, the light curve, reading a picture between its pixels as the CPU renderer
// does (render/image.rs), and the random numbers some effects use. Pictures are linear-light, premultiplied RGBA,
// rows down, pixel (i, j) covering i…i+1 and j…j+1.

struct Params { v: array<vec4<f32>, 16> }

@group(0) @binding(0) var<uniform> P: Params;
// The picture worked on, and a second one some passes mix with it (a blurred copy, the canvas, a chroma plane).
@group(0) @binding(1) var A: texture_2d<f32>;
@group(0) @binding(2) var B: texture_2d<f32>;
@group(0) @binding(3) var dst: texture_storage_2d<rgba16float, write>;
// Tables: curves, 1D looks, masks, the glitch's random numbers. Where a pass's own start is: in its parameters.
@group(0) @binding(4) var<storage, read> D: array<f32>;
// The colour match's and the look's 3D tables.
@group(0) @binding(5) var L0: texture_3d<f32>;
@group(0) @binding(6) var L1: texture_3d<f32>;
// A third picture, for the few passes that mix three (Remove background: the picture, its mask, what goes behind).
@group(0) @binding(7) var C: texture_2d<f32>;

fn pf(i: u32) -> f32 { return P.v[i / 4u][i % 4u]; }
fn pu(i: u32) -> u32 { return bitcast<u32>(pf(i)); }
fn pi(i: u32) -> i32 { return bitcast<i32>(pf(i)); }

fn size_of(t: texture_2d<f32>) -> vec2<i32> { return vec2<i32>(textureDimensions(t)); }

// MARK: Light (render/color.rs)

fn to_linear1(v: f32) -> f32 {
    let a = abs(v);
    var l: f32;
    if (a < 0.081) { l = a / 4.5; } else { l = pow((a + 0.099) / 1.099, 1.0 / 0.45); }
    return select(l, -l, v < 0.0);
}

fn to_display1(l: f32) -> f32 {
    let a = abs(l);
    var v: f32;
    if (a < 0.018) { v = a * 4.5; } else { v = 1.099 * pow(a, 0.45) - 0.099; }
    return select(v, -v, l < 0.0);
}

fn to_linear3(c: vec3<f32>) -> vec3<f32> { return vec3<f32>(to_linear1(c.x), to_linear1(c.y), to_linear1(c.z)); }
fn to_display3(c: vec3<f32>) -> vec3<f32> { return vec3<f32>(to_display1(c.x), to_display1(c.y), to_display1(c.z)); }

// MARK: Reading pictures

fn load_clamped(t: texture_2d<f32>, x: i32, y: i32) -> vec4<f32> {
    let s = size_of(t);
    return textureLoad(t, vec2<i32>(clamp(x, 0, s.x - 1), clamp(y, 0, s.y - 1)), 0);
}

fn load_clear(t: texture_2d<f32>, x: i32, y: i32) -> vec4<f32> {
    let s = size_of(t);
    if (x < 0 || y < 0 || x >= s.x || y >= s.y) { return vec4<f32>(0.0); }
    return textureLoad(t, vec2<i32>(x, y), 0);
}

fn finite2(x: f32, y: f32) -> bool {
    // NaN fails both; infinities fail the bound.
    return abs(x) < 1.0e30 && abs(y) < 1.0e30;
}

// Between pixels, edge pixels going on outside (`Image::sample`).
fn sample_clamped(t: texture_2d<f32>, x: f32, y: f32) -> vec4<f32> {
    if (!finite2(x, y)) { return vec4<f32>(0.0); }
    let u = x - 0.5;
    let v = y - 0.5;
    let fx = floor(u);
    let fy = floor(v);
    let tx = u - fx;
    let ty = v - fy;
    let ix = i32(fx);
    let iy = i32(fy);
    let a = load_clamped(t, ix, iy);
    let b = load_clamped(t, ix + 1, iy);
    let c = load_clamped(t, ix, iy + 1);
    let d = load_clamped(t, ix + 1, iy + 1);
    let top = a + (b - a) * tx;
    let bottom = c + (d - c) * tx;
    return top + (bottom - top) * ty;
}

// Between pixels, clear outside (`Image::sample_clear`).
fn sample_clear(t: texture_2d<f32>, x: f32, y: f32) -> vec4<f32> {
    if (!finite2(x, y)) { return vec4<f32>(0.0); }
    let u = x - 0.5;
    let v = y - 0.5;
    let fx = floor(u);
    let fy = floor(v);
    let tx = u - fx;
    let ty = v - fy;
    let ix = i32(fx);
    let iy = i32(fy);
    let a = load_clear(t, ix, iy);
    let b = load_clear(t, ix + 1, iy);
    let c = load_clear(t, ix, iy + 1);
    let d = load_clear(t, ix + 1, iy + 1);
    let top = a + (b - a) * tx;
    let bottom = c + (d - c) * tx;
    return top + (bottom - top) * ty;
}

fn sample_edges(t: texture_2d<f32>, x: f32, y: f32, clear: bool) -> vec4<f32> {
    if (clear) { return sample_clear(t, x, y); }
    return sample_clamped(t, x, y);
}

// Core Image's coordinates (y up) for kernels ported as they are (`Image::sample_ci`).
fn sample_ci(t: texture_2d<f32>, x: f32, y: f32) -> vec4<f32> {
    return sample_clamped(t, x, f32(size_of(t).y) - y);
}

fn smoothstep1(a: f32, b: f32, x: f32) -> f32 {
    let t = clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// MARK: 64-bit whole numbers, as (low, high) halves: the CPU's hashes are 64-bit.

fn mul32(a: u32, b: u32) -> vec2<u32> {
    let a0 = a & 0xffffu;
    let a1 = a >> 16u;
    let b0 = b & 0xffffu;
    let b1 = b >> 16u;
    let p00 = a0 * b0;
    let p01 = a0 * b1;
    let p10 = a1 * b0;
    let p11 = a1 * b1;
    let mid = (p00 >> 16u) + (p01 & 0xffffu) + (p10 & 0xffffu);
    let lo = (p00 & 0xffffu) | (mid << 16u);
    let hi = p11 + (p01 >> 16u) + (p10 >> 16u) + (mid >> 16u);
    return vec2<u32>(lo, hi);
}

fn mul64(a: vec2<u32>, b: vec2<u32>) -> vec2<u32> {
    let ll = mul32(a.x, b.x);
    return vec2<u32>(ll.x, ll.y + a.x * b.y + a.y * b.x);
}

// x ^= x >> 33
fn xs33(x: vec2<u32>) -> vec2<u32> { return vec2<u32>(x.x ^ (x.y >> 1u), x.y); }

// `effects::motion::hash`.
fn hash64(v: vec2<u32>) -> vec2<u32> {
    var x = xs33(v);
    x = mul64(x, vec2<u32>(0xED558CCDu, 0xFF51AFD7u));
    x = xs33(x);
    x = mul64(x, vec2<u32>(0x1A85EC53u, 0xC4CEB9FEu));
    return xs33(x);
}

fn from_i32(i: i32) -> vec2<u32> { return vec2<u32>(bitcast<u32>(i), select(0u, 0xffffffffu, i < 0)); }

// `effects::hash3`: a number in 0…1 from three whole numbers (PCG's output step, chained), the same bits as on the
// processor.
fn pcg(v: u32) -> u32 {
    let s = v * 747796405u + 2891336453u;
    let w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}

fn hash3(a: u32, b: u32, c: u32) -> f32 { return f32(pcg(a ^ pcg(b ^ pcg(c))) >> 8u) / 16777216.0; }
