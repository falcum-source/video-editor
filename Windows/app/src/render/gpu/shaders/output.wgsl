// The finished frame out of linear light: 8-bit Rec. 709 for the screen and the export (`Image::write_bytes`), and
// the export's NV12 made from those bytes as `export::picture::to_nv12` makes it.

struct Params { v: array<vec4<f32>, 16> }

@group(0) @binding(0) var<uniform> P: Params;
@group(0) @binding(1) var A: texture_2d<f32>;
@group(0) @binding(2) var out8: texture_storage_2d<rgba8unorm, write>;
@group(0) @binding(3) var<storage, read_write> words: array<u32>;

fn pu(i: u32) -> u32 { return bitcast<u32>(P.v[i / 4u][i % 4u]); }

fn to_display1(l: f32) -> f32 {
    let a = abs(l);
    var v: f32;
    if (a < 0.018) { v = a * 4.5; } else { v = 1.099 * pow(a, 0.45) - 0.099; }
    return select(v, -v, l < 0.0);
}

// Linear 0…1 to a byte's value, rounded as the CPU rounds (half up).
fn byte(l: f32) -> f32 {
    if (!(l > 0.0)) { return 0.0; }
    if (l >= 1.0) { return 255.0; }
    return floor(to_display1(l) * 255.0 + 0.5);
}

// 0: straight colours instead of premultiplied.
@compute @workgroup_size(8, 8)
fn encode(@builtin(global_invocation_id) id: vec3<u32>) {
    let s = vec2<i32>(textureDimensions(out8));
    if (i32(id.x) >= s.x || i32(id.y) >= s.y) { return; }
    let p = textureLoad(A, vec2<i32>(id.xy), 0);
    let a = clamp(p.a, 0.0, 1.0);
    var o = vec4<f32>(0.0);
    if (a >= 1.0) {
        o = vec4<f32>(byte(p.r), byte(p.g), byte(p.b), 255.0);
    } else if (a > 0.0) {
        let c = clamp(p.rgb / a, vec3<f32>(0.0), vec3<f32>(1.0));
        let e = vec3<f32>(to_display1(c.r), to_display1(c.g), to_display1(c.b)) * 255.0;
        var v = e * a;
        if (pu(0u) != 0u) { v = e; }
        o = vec4<f32>(floor(v + 0.5), floor(a * 255.0 + 0.5));
    }
    textureStore(out8, vec2<i32>(id.xy), o / 255.0);
}

fn rgb8(x: i32, y: i32) -> vec3<i32> { return vec3<i32>(round(textureLoad(A, vec2<i32>(x, y), 0).rgb * 255.0)); }

fn luma8(c: vec3<i32>) -> u32 { return u32(clamp((47 * c.r + 157 * c.g + 16 * c.b + 128) / 256 + 16, 0, 255)); }

// One word (four bytes) of NV12 per thread. 0: width, 1: height, 2: the brightness plane's words, 3: all words.
@compute @workgroup_size(64)
fn nv12(@builtin(global_invocation_id) id: vec3<u32>) {
    let i = id.x + id.y * 65535u * 64u;
    let w = pu(0u);
    let h = pu(1u);
    if (i >= pu(3u)) { return; }
    var word = 0u;
    if (i < pu(2u)) {
        for (var k = 0u; k < 4u; k++) {
            let b = i * 4u + k;
            word |= luma8(rgb8(i32(b % w), i32(b / w))) << (8u * k);
        }
    } else {
        let plane = w * (h / 2u);
        for (var k = 0u; k < 4u; k++) {
            let b = (i - pu(2u)) * 4u + k;
            if (b >= plane) { break; }
            let row = b / w;
            let col = b % w;
            let x = i32(col & ~1u);
            let y = i32(row * 2u);
            let s = rgb8(x, y) + rgb8(x + 1, y) + rgb8(x, y + 1) + rgb8(x + 1, y + 1);
            let c = (s + vec3<i32>(2)) / 4;
            var v: i32;
            if ((col & 1u) == 0u) {
                v = (-26 * c.r - 86 * c.g + 112 * c.b + 128 * 256 + 128) / 256;
            } else {
                v = (112 * c.r - 102 * c.g - 10 * c.b + 128 * 256 + 128) / 256;
            }
            word |= u32(clamp(v, 0, 255)) << (8u * k);
        }
    }
    words[i] = word;
}

// NV12 as `nv12` makes it, laid out for a copy into a texture's two planes: rows `pitch` bytes apart, the colour
// plane from byte `chroma` on, padding left at 0. 0: width, 1: height, 2: pitch, 3: all words, 4: chroma.
@compute @workgroup_size(64)
fn nv12_pitched(@builtin(global_invocation_id) id: vec3<u32>) {
    let i = id.x + id.y * 65535u * 64u;
    let w = pu(0u);
    let h = pu(1u);
    let pitch = pu(2u);
    let chroma = pu(4u);
    if (i >= pu(3u)) { return; }
    var word = 0u;
    let b0 = i * 4u;
    for (var k = 0u; k < 4u; k++) {
        let b = b0 + k;
        if (b < chroma) {
            let row = b / pitch;
            let col = b % pitch;
            if (row < h && col < w) { word |= luma8(rgb8(i32(col), i32(row))) << (8u * k); }
        } else {
            let row = (b - chroma) / pitch;
            let col = (b - chroma) % pitch;
            if (row < h / 2u && col < w) {
                let x = i32(col & ~1u);
                let y = i32(row * 2u);
                let s = rgb8(x, y) + rgb8(x + 1, y) + rgb8(x, y + 1) + rgb8(x + 1, y + 1);
                let c = (s + vec3<i32>(2)) / 4;
                var v: i32;
                if ((col & 1u) == 0u) {
                    v = (-26 * c.r - 86 * c.g + 112 * c.b + 128 * 256 + 128) / 256;
                } else {
                    v = (112 * c.r - 102 * c.g - 10 * c.b + 128 * 256 + 128) / 256;
                }
                word |= u32(clamp(v, 0, 255)) << (8u * k);
            }
        }
    }
    words[i] = word;
}

// MARK: 10 bits (export/picture.rs `to_p010`, `to_p010_hdr`)

fn ten_bit(v: f32) -> u32 { return u32(clamp(round(v), 0.0, 1023.0)) << 6u; }

// A premultiplied linear pixel as stored Rec. 709 values over black, 0…1, not rounded (`picture::encoded`).
fn encoded709(p: vec4<f32>) -> vec3<f32> {
    var a = clamp(p.a, 0.0, 1.0);
    if (!(a > 0.0)) { return vec3<f32>(0.0); }
    if (a >= 1.0) {
        let c = clamp(p.rgb, vec3<f32>(0.0), vec3<f32>(1.0));
        return vec3<f32>(to_display1(c.r), to_display1(c.g), to_display1(c.b));
    }
    let c = clamp(p.rgb / a, vec3<f32>(0.0), vec3<f32>(1.0));
    return vec3<f32>(to_display1(c.r), to_display1(c.g), to_display1(c.b)) * a;
}

fn pq_encode_nits(nits: f32) -> f32 {
    let m1 = 2610.0 / 16384.0;
    let m2 = 2523.0 / 4096.0 * 128.0;
    let c1 = 3424.0 / 4096.0;
    let c2 = 2413.0 / 4096.0 * 32.0;
    let c3 = 2392.0 / 4096.0 * 32.0;
    let p = pow(clamp(nits / 10000.0, 0.0, 1.0), m1);
    return pow((c1 + c2 * p) / (1.0 + c3 * p), m2);
}

fn hlg_oetf(e: f32) -> f32 {
    let a = 0.17883277;
    let b = 1.0 - 4.0 * a;
    let c = 0.5 - a * log(4.0 * a);
    let x = max(e, 0.0);
    if (x <= 1.0 / 12.0) { return sqrt(3.0 * x); }
    return a * log(12.0 * x - b) + c;
}

fn luma2020(c: vec3<f32>) -> f32 { return 0.2627 * c.r + 0.6780 * c.g + 0.0593 * c.b; }

// Linear Rec. 709 light (reference white 1) as BT.2020 PQ (1) or HLG (2) values (`render::hdr::encode`).
fn encode_hdr(p: vec4<f32>, mode: u32) -> vec3<f32> {
    var rgb = p.rgb;
    rgb = select(vec3<f32>(0.0), max(rgb, vec3<f32>(0.0)), abs(rgb) < vec3<f32>(1.0e30));
    let wide = vec3<f32>(dot(vec3<f32>(0.6274, 0.3293, 0.0433), rgb), dot(vec3<f32>(0.0691, 0.9195, 0.0114), rgb),
                         dot(vec3<f32>(0.0164, 0.0880, 0.8956), rgb));
    if (mode == 1u) {
        return vec3<f32>(pq_encode_nits(wide.r * 203.0), pq_encode_nits(wide.g * 203.0), pq_encode_nits(wide.b * 203.0));
    }
    let nits = max(wide, vec3<f32>(0.0)) * 203.0;
    let yd = luma2020(nits);
    if (!(yd > 0.0)) { return vec3<f32>(0.0); }
    let ys = pow(yd / 1000.0, 1.0 / 1.2);
    let k = 1000.0 * pow(ys, 0.2);
    return vec3<f32>(hlg_oetf(min(nits.r / k, 1.0)), hlg_oetf(min(nits.g / k, 1.0)), hlg_oetf(min(nits.b / k, 1.0)));
}

fn stored(x: i32, y: i32, mode: u32) -> vec3<f32> {
    let p = textureLoad(A, vec2<i32>(x, y), 0);
    if (mode == 0u) { return encoded709(p); }
    return encode_hdr(p, mode);
}

fn luma_of(c: vec3<f32>, mode: u32) -> f32 {
    if (mode == 0u) { return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b; }
    return luma2020(c);
}

// One word (two 16-bit values) of P010 per thread, from the float canvas (A). 0: width, 1: height, 2: the
// brightness plane's words, 3: all words, 4: 0 Rec. 709, 1 PQ, 2 HLG.
@compute @workgroup_size(64)
fn p010(@builtin(global_invocation_id) id: vec3<u32>) {
    let i = id.x + id.y * 65535u * 64u;
    let w = pu(0u);
    let mode = pu(4u);
    if (i >= pu(3u)) { return; }
    if (i < pu(2u)) {
        var word = 0u;
        for (var k = 0u; k < 2u; k++) {
            let v = i * 2u + k;
            let c = stored(i32(v % w), i32(v / w), mode);
            word |= ten_bit(64.0 + 876.0 * luma_of(c, mode)) << (16u * k);
        }
        words[i] = word;
        return;
    }
    let j = i - pu(2u);
    let pairs = w / 2u;
    let x = i32((j % pairs) * 2u);
    let y = i32((j / pairs) * 2u);
    let sum = (stored(x, y, mode) + stored(x + 1, y, mode) + stored(x, y + 1, mode) + stored(x + 1, y + 1, mode)) / 4.0;
    let yy = luma_of(sum, mode);
    var cb = 1.8556;
    var cr = 1.5748;
    if (mode != 0u) { cb = 1.8814; cr = 1.4746; }
    words[i] = ten_bit(512.0 + 896.0 * (sum.b - yy) / cb) | (ten_bit(512.0 + 896.0 * (sum.r - yy) / cr) << 16u);
}
