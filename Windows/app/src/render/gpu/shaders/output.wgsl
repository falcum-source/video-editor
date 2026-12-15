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
