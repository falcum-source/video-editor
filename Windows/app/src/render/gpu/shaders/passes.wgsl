// Every pass that writes a working picture (linear, premultiplied, 16-bit float). Each entry point is the GPU
// twin of a step of the CPU renderer, named in its comment; the numbers it needs are in `P`, in the order the
// Rust side (gpu/layer.rs) writes them.

fn dst_size() -> vec2<i32> { return vec2<i32>(textureDimensions(dst)); }

fn put(id: vec3<u32>, c: vec4<f32>) { textureStore(dst, vec2<i32>(id.xy), c); }

fn outside(id: vec3<u32>) -> bool {
    let s = dst_size();
    return i32(id.x) >= s.x || i32(id.y) >= s.y;
}

fn here(id: vec3<u32>) -> vec4<f32> { return textureLoad(A, vec2<i32>(id.xy), 0); }

// Core Image's coordinates of the centre of pixel (x, y) of a picture `h` high (`effects::ci`).
fn ci(id: vec3<u32>, h: f32) -> vec2<f32> { return vec2<f32>(f32(id.x) + 0.5, h - (f32(id.y) + 0.5)); }

// MARK: Pictures in

// 8-bit RGBA or BGRA in Rec. 709's curve, straight or premultiplied (`Image::from_bytes`).
// 0: BGRA order, 1: premultiplied.
@compute @workgroup_size(8, 8)
fn in_rgba8(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    var s = here(id);
    if (pu(0u) != 0u) { s = s.bgra; }
    let a8 = round(s.a * 255.0);
    if (a8 >= 255.0) { put(id, vec4<f32>(to_linear3(s.rgb), 1.0)); return; }
    if (a8 <= 0.0) { put(id, vec4<f32>(0.0)); return; }
    let a = a8 / 255.0;
    var c = s.rgb;
    if (pu(1u) != 0u) { c = min(c / a, vec3<f32>(1.0)); }
    put(id, vec4<f32>(to_linear3(c) * a, a));
}

// 16 bits a channel (an HDR video's frame in its file's coding), opaque, read with Rec. 709's curve.
@compute @workgroup_size(8, 8)
fn in_rgba16(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, vec4<f32>(to_linear3(here(id).rgb), 1.0));
}

// NV12: a brightness plane (A, one channel) and a half-size plane of colour pairs (B, two channels).
// 0: BT.601 instead of BT.709, 1: full range instead of video range.
@compute @workgroup_size(8, 8)
fn in_nv12(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let y8 = textureLoad(A, vec2<i32>(id.xy), 0).r;
    // The colour planes' samples sit between each 2×2 block: read between them.
    let uv = sample_clamped(B, (f32(id.x) + 0.5) * 0.5, (f32(id.y) + 0.5) * 0.5).rg;
    var yy: f32;
    var cb: f32;
    var cr: f32;
    if (pu(1u) != 0u) {
        yy = y8;
        cb = uv.x - 128.0 / 255.0;
        cr = uv.y - 128.0 / 255.0;
    } else {
        yy = (y8 * 255.0 - 16.0) / 219.0;
        cb = (uv.x * 255.0 - 128.0) / 224.0;
        cr = (uv.y * 255.0 - 128.0) / 224.0;
    }
    var rgb: vec3<f32>;
    if (pu(0u) != 0u) {
        rgb = vec3<f32>(yy + 1.402 * cr, yy - 0.344136 * cb - 0.714136 * cr, yy + 1.772 * cb);
    } else {
        rgb = vec3<f32>(yy + 1.5748 * cr, yy - 0.187324 * cb - 0.468124 * cr, yy + 1.8556 * cb);
    }
    put(id, vec4<f32>(to_linear3(clamp(rgb, vec3<f32>(0.0), vec3<f32>(1.0))), 1.0));
}

// A picture as it is (32-bit floats in, an adjustment layer's copy of the canvas).
@compute @workgroup_size(8, 8)
fn copy(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, here(id));
}

// Every value times 0: 0 (a fade, opacity, a picture that can't be drawn).
@compute @workgroup_size(8, 8)
fn scale(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, here(id) * pf(0u));
}

// MARK: Blurs (render/blur.rs)

// A smaller picture (A) stretched over this one, read between its pixels (the preview's large blurs).
@compute @workgroup_size(8, 8)
fn enlarge(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(size_of(A));
    let d = vec2<f32>(textureDimensions(dst));
    put(id, sample_clamped(A, (f32(id.x) + 0.5) * s.x / d.x, (f32(id.y) + 0.5) * s.y / d.y));
}

fn axis(id: vec3<u32>, dir: u32, o: i32) -> vec4<f32> {
    if (dir == 0u) { return load_clamped(A, i32(id.x) + o, i32(id.y)); }
    return load_clamped(A, i32(id.x), i32(id.y) + o);
}

// One pass of an exact Gaussian. 0: direction (0 along rows), 1: reach, 2: where its weights start in D.
@compute @workgroup_size(8, 8)
fn gauss(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let dir = pu(0u);
    let r = pi(1u);
    let off = pu(2u);
    var acc = vec4<f32>(0.0);
    for (var k = -r; k <= r; k++) { acc += axis(id, dir, k) * D[off + u32(k + r)]; }
    put(id, acc);
}

// One box of the three that make a large Gaussian. 0: direction, 1: half-width.
@compute @workgroup_size(8, 8)
fn box_blur(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let dir = pu(0u);
    let r = pi(1u);
    var acc = vec4<f32>(0.0);
    for (var k = -r; k <= r; k++) { acc += axis(id, dir, k); }
    put(id, acc / f32(2 * r + 1));
}

// One comb of `along_line`. 0: reads, 1: spacing, 2, 3: direction.
@compute @workgroup_size(8, 8)
fn comb_line(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let k = pu(0u);
    let spacing = pf(1u);
    let d = vec2<f32>(pf(2u), pf(3u));
    let c = vec2<f32>(f32(id.x) + 0.5, f32(id.y) + 0.5);
    let mid = (f32(k) - 1.0) / 2.0;
    var acc = vec4<f32>(0.0);
    for (var i = 0u; i < k; i++) {
        let o = (f32(i) - mid) * spacing;
        acc += sample_clamped(A, c.x + o * d.x, c.y + o * d.y);
    }
    put(id, acc / f32(k));
}

// One comb of `zoom`. 0: reads, 1: spacing, 2, 3: centre.
@compute @workgroup_size(8, 8)
fn comb_zoom(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let k = pu(0u);
    let spacing = pf(1u);
    let p = vec2<f32>(f32(id.x) + 0.5, f32(id.y) + 0.5);
    let v = vec2<f32>(pf(2u), pf(3u)) - p;
    var acc = vec4<f32>(0.0);
    for (var i = 0u; i < k; i++) {
        let s = f32(i) * spacing;
        acc += sample_clamped(A, p.x + v.x * s, p.y + v.y * s);
    }
    put(id, acc / f32(k));
}

// `spin`. 0: reads, 1, 2: centre, 3: clear outside, 4: the whole turn.
@compute @workgroup_size(8, 8)
fn spin(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let n = pu(0u);
    let c = vec2<f32>(pf(1u), pf(2u));
    let clear = pu(3u) != 0u;
    let angle = pf(4u);
    let d = vec2<f32>(f32(id.x) + 0.5 - c.x, -(f32(id.y) + 0.5 - c.y));
    var acc = vec4<f32>(0.0);
    for (var i = 0u; i < n; i++) {
        var t = 0.0;
        if (n > 1u) { t = (f32(i) / f32(n - 1u) - 0.5) * angle; }
        let co = cos(t);
        let si = sin(t);
        let r = vec2<f32>(d.x * co - d.y * si, d.x * si + d.y * co);
        acc += sample_edges(A, c.x + r.x, c.y - r.y, clear);
    }
    put(id, acc / f32(n));
}

// One pass of `grow`: the largest value within the reach along a row or column. 0: direction, 1: reach.
@compute @workgroup_size(8, 8)
fn grow(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let dir = pu(0u);
    let r = pi(1u);
    let s = size_of(A);
    var at = i32(id.x);
    var len = s.x;
    if (dir != 0u) { at = i32(id.y); len = s.y; }
    let a = max(at - r, 0);
    let b = min(at + r, len - 1);
    var m = vec4<f32>(0.0);
    for (var i = a; i <= b; i++) {
        var q: vec4<f32>;
        if (dir == 0u) { q = textureLoad(A, vec2<i32>(i, i32(id.y)), 0); } else { q = textureLoad(A, vec2<i32>(i32(id.x), i), 0); }
        m = max(m, q);
    }
    put(id, m);
}

// `bloom`'s mix: the picture (A) brightened by its blurred copy (B). 0: strength.
@compute @workgroup_size(8, 8)
fn bloom(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    var p = here(id);
    let b = textureLoad(B, vec2<i32>(id.xy), 0);
    let glow = max(b.rgb * pf(0u), vec3<f32>(0.0));
    let c = p.rgb + glow * max(vec3<f32>(p.a) - p.rgb, vec3<f32>(0.0));
    put(id, vec4<f32>(c, p.a));
}

// Sharpen (CIUnsharpMask): the picture (A) plus some of what its blur (B) takes away. 0: amount.
@compute @workgroup_size(8, 8)
fn sharpen(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let p = here(id);
    let b = textureLoad(B, vec2<i32>(id.xy), 0);
    var o = p + (p - b) * pf(0u);
    o.a = clamp(o.a, 0.0, 1.0);
    put(id, o);
}

// MARK: Effects (render/effects.rs)

// 0: intensity, 1: reach.
@compute @workgroup_size(8, 8)
fn vignette(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(dst_size());
    let p = here(id);
    let d = length(vec2<f32>(f32(id.x) + 0.5 - s.x / 2.0, f32(id.y) + 0.5 - s.y / 2.0));
    let t = min(d / pf(1u), 1.0);
    let k = clamp(1.0 - pf(0u) * t * t, 0.0, 1.0);
    put(id, vec4<f32>(p.rgb * k, p.a));
}

fn hue_sat_turns(c: vec3<f32>) -> vec2<f32> {
    let hi = max(max(c.r, c.g), c.b);
    let lo = min(min(c.r, c.g), c.b);
    let delta = hi - lo;
    var hue = 0.0;
    if (delta > 0.0) {
        if (hi == c.r) { hue = ((c.g - c.b) / delta + 6.0) % 6.0; }
        else if (hi == c.g) { hue = (c.b - c.r) / delta + 2.0; }
        else { hue = (c.r - c.g) / delta + 4.0; }
    }
    var sat = 0.0;
    if (hi > 0.0) { sat = delta / hi; }
    return vec2<f32>(hue, sat);
}

// 0: key hue (turns), 1: tolerance, 2: softness, 3: spill.
@compute @workgroup_size(8, 8)
fn chroma_key(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    if (s.a <= 0.0) { put(id, s); return; }
    var c = s.rgb / s.a;
    let hi = max(max(c.r, c.g), c.b);
    let hs = hue_sat_turns(c);
    let hue = hs.x / 6.0;
    let sat = hs.y;
    let tol = pf(1u);
    let soft = pf(2u);
    var d = abs(hue - pf(0u));
    d = min(d, 1.0 - d) * 2.0;
    let colourful = smoothstep1(0.08, 0.25, sat) * smoothstep1(0.03, 0.15, hi);
    let key = (1.0 - smoothstep1(tol, tol + soft + 0.0001, d)) * colourful;
    let near = (1.0 - smoothstep1(tol, tol + soft + 0.2, d)) * colourful;
    let grey = c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722;
    let m = clamp(pf(3u) * near, 0.0, 1.0);
    c = c + (vec3<f32>(grey) - c) * m;
    let a = s.a * (1.0 - key);
    put(id, vec4<f32>(c * a, a));
}

fn grain_noise(ix: i32, iy: i32) -> f32 {
    let a = mul64(from_i32(ix), vec2<u32>(0x7F4A7C15u, 0x9E3779B9u));
    let b = mul64(from_i32(iy), vec2<u32>(0x27D4EB4Fu, 0xC2B2AE3Du));
    let v = hash64(a ^ b);
    return f32(v.y >> 8u) / 16777216.0;
}

// Film grain. 0: amount, 1: cell, 2, 3: where in the noise.
@compute @workgroup_size(8, 8)
fn grain(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let p = here(id);
    let h = f32(dst_size().y);
    let cell = pf(1u);
    let u = (f32(id.x) + 0.5) / cell + pf(2u) - 0.5;
    let v = (h - f32(id.y) - 0.5) / cell + pf(3u) - 0.5;
    let fu = floor(u);
    let fv = floor(v);
    let tu = u - fu;
    let tv = v - fv;
    let iu = i32(fu);
    let iv = i32(fv);
    let top = grain_noise(iu, iv) + (grain_noise(iu + 1, iv) - grain_noise(iu, iv)) * tu;
    let bottom = grain_noise(iu, iv + 1) + (grain_noise(iu + 1, iv + 1) - grain_noise(iu, iv + 1)) * tu;
    let n = top + (bottom - top) * tv;
    let amount = pf(0u);
    let k = 1.0 - amount / 2.0 + amount * n;
    put(id, vec4<f32>(p.rgb * k, p.a));
}

// `pixelate`. 0: block size, 1, 2: where blocks start.
@compute @workgroup_size(8, 8)
fn pixelate(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let size = pf(0u);
    let o = vec2<f32>(pf(1u), pf(2u));
    let bx = floor((f32(id.x) + 0.5 - o.x) / size);
    let by = floor((f32(id.y) + 0.5 - o.y) / size);
    put(id, sample_clamped(A, o.x + (bx + 0.5) * size, o.y + (by + 0.5) * size));
}

// `Affine2::warp`: 0–3 the inverse's a, b, c, d; 4, 5: the forward move; 6: clear outside.
@compute @workgroup_size(8, 8)
fn warp(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let px = f32(id.x) + 0.5 - pf(4u);
    let py = f32(id.y) + 0.5 - pf(5u);
    put(id, sample_edges(A, pf(0u) * px + pf(2u) * py, pf(1u) * px + pf(3u) * py, pu(6u) != 0u));
}

// RGB split, in Core Image's coordinates. 0, 1: the offset.
@compute @workgroup_size(8, 8)
fn rgb_split(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let h = f32(dst_size().y);
    let p = ci(id, h);
    let o = vec2<f32>(pf(0u), pf(1u));
    let r = sample_ci(A, p.x + o.x, p.y + o.y);
    let g = sample_ci(A, p.x, p.y);
    let b = sample_ci(A, p.x - o.x, p.y - o.y);
    put(id, vec4<f32>(r.r, g.g, b.b, max(max(g.a, r.a), b.a)));
}

// The glitch kernel with its random numbers worked out on the processor (`effects::glitch`): per band of rows
// (slid?, slide, colour jitter) and per block (moved?, x, y). 0: band height, 1: block, 2: intensity,
// 3: slice shift, 4: block shift, 5: jitter, 6: bands' start in D, 7: bands, 8: blocks' start, 9, 10: blocks across
// and down.
@compute @workgroup_size(8, 8)
fn glitch(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let h = f32(dst_size().y);
    let q = ci(id, h);
    var p = q;
    let intensity = pf(2u);
    let band = u32(clamp(floor(q.y / pf(0u)), 0.0, f32(pu(7u) - 1u)));
    let bo = pu(6u) + band * 3u;
    var slid = 0.0;
    if (D[bo] >= 1.0 - intensity * 0.55) { slid = 1.0; }
    p.x += (D[bo + 1u] - 0.5) * 2.0 * pf(3u) * slid;
    let b = max(pf(1u), 1.0);
    let cx = u32(clamp(floor(q.x / b), 0.0, f32(pu(9u) - 1u)));
    let cy = u32(clamp(floor(q.y / b), 0.0, f32(pu(10u) - 1u)));
    let co = pu(8u) + (cy * pu(9u) + cx) * 3u;
    var moved = 0.0;
    if (D[co] >= 1.0 - intensity * 0.3) { moved = 1.0; }
    p.x += (D[co + 1u] - 0.5) * 2.0 * pf(4u) * moved;
    p.y += (D[co + 2u] - 0.5) * 2.0 * pf(4u) * moved;
    let j = pf(5u) * intensity * (0.4 + 0.6 * max(slid, moved));
    let jx = (D[bo + 2u] - 0.5) * 2.0 * j;
    let r = sample_ci(A, p.x + jx, p.y);
    let g = sample_ci(A, p.x, p.y);
    let bl = sample_ci(A, p.x - jx, p.y);
    put(id, vec4<f32>(r.r, g.g, bl.b, max(max(g.a, r.a), bl.a)));
}

// A glitch transition's colours pulled apart along x. 0: amount, 1: clear outside.
@compute @workgroup_size(8, 8)
fn rgb_apart(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let p = vec2<f32>(f32(id.x) + 0.5, f32(id.y) + 0.5);
    let clear = pu(1u) != 0u;
    let r = sample_edges(A, p.x + pf(0u), p.y, clear);
    let g = here(id);
    let b = sample_edges(A, p.x - pf(0u), p.y, clear);
    put(id, vec4<f32>(r.r, g.g, b.b, max(max(g.a, r.a), b.a)));
}

// The VHS look (`effects::vhs`). 0: amount, 1: scan lines, 2: lines, 3: colour bleed, 4: noise, 5: seed.
@compute @workgroup_size(8, 8)
fn vhs(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let sz = dst_size();
    let h = f32(sz.y);
    let q = ci(id, h);
    var px = q.x;
    let py = q.y;
    let ix = id.x;
    let iy = u32(sz.y) - 1u - id.y;
    let amount = pf(0u);
    let scan = pf(1u);
    let lines = pf(2u);
    let bleed = pf(3u);
    let noise = pf(4u);
    let seed = pu(5u);
    let v = py / max(h, 1.0);
    let bc = f32(seed) * 0.0137;
    let band_centre = bc - floor(bc);
    let in_band = 1.0 - smoothstep1(0.0, 0.06, abs(v - band_centre));
    px += (hash3(iy / 2u, 3u, seed) - 0.5) * (1.5 + 18.0 * in_band) * amount;
    let c = sample_ci(A, px, py);
    let r = sample_ci(A, px + bleed, py);
    let b = sample_ci(A, px - bleed, py);
    var colour = vec3<f32>(r.r, c.g, b.b);
    let grey = colour.r * 0.299 + colour.g * 0.587 + colour.b * 0.114;
    let washed = (vec3<f32>(grey) + (colour - vec3<f32>(grey)) * 0.75) * vec3<f32>(1.04, 1.0, 0.94);
    colour += (washed - colour) * amount;
    let line_length = max(h / max(lines, 1.0), 1.0);
    let wave = 0.5 + 0.5 * cos(6.2831855 * py / line_length);
    let n = (hash3(ix, iy, seed) - 0.5) * noise * 0.35 + in_band * noise * 0.25 * hash3(iy, ix, seed + 1u);
    let a = max(max(c.a, r.a), b.a);
    let o = clamp(colour * (1.0 - scan * 0.45 * wave) + vec3<f32>(n * c.a), vec3<f32>(0.0), vec3<f32>(a));
    put(id, vec4<f32>(o, a));
}

// The flash effect's kernel. 0: strength.
@compute @workgroup_size(8, 8)
fn flash(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let k = pf(0u);
    let m = clamp(k * 0.6, 0.0, 1.0);
    let c = min(s.rgb + (vec3<f32>(s.a) - s.rgb) * m + s.rgb * k * 0.4, vec3<f32>(s.a));
    put(id, vec4<f32>(c, s.a));
}

// A flash transition's white. 0: how white.
@compute @workgroup_size(8, 8)
fn whiten(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let k = pf(0u);
    put(id, vec4<f32>(vec3<f32>(k * s.a) + s.rgb * (1.0 - k), s.a));
}

// 0: mode.
@compute @workgroup_size(8, 8)
fn mirror(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(dst_size());
    let w = s.x;
    let h = s.y;
    var q = ci(id, h);
    let mode = pi(0u);
    if (mode == 0 && q.x > w * 0.5) { q.x = w - q.x; }
    if (mode == 1 && q.x < w * 0.5) { q.x = w - q.x; }
    if (mode == 2 && q.y < h * 0.5) { q.y = h - q.y; }
    if (mode == 3 && q.y > h * 0.5) { q.y = h - q.y; }
    if (mode == 4) {
        if (q.x > w * 0.5) { q.x = w - q.x; }
        if (q.y < h * 0.5) { q.y = h - q.y; }
    }
    put(id, sample_ci(A, q.x, q.y));
}

fn rem_euclid(a: f32, b: f32) -> f32 {
    let r = a % b;
    return select(r, r + abs(b), r < 0.0);
}

// 0: start angle, 1: wedge.
@compute @workgroup_size(8, 8)
fn kaleidoscope(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(dst_size());
    let p = ci(id, s.y);
    let d = p - s / 2.0;
    let r = length(d);
    let start = pf(0u);
    let wedge = pf(1u);
    var a = rem_euclid(atan2(d.y, d.x) - start, wedge);
    if (a > wedge / 2.0) { a = wedge - a; }
    a = a + start;
    put(id, sample_ci(A, s.x / 2.0 + r * cos(a), s.y / 2.0 + r * sin(a)));
}

// 0: bend (−amount / 2), 1: zoom, 2: half the diagonal.
@compute @workgroup_size(8, 8)
fn lens(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(dst_size());
    let hd = pf(2u);
    let k = pf(0u);
    let p = vec2<f32>(f32(id.x) + 0.5 - s.x / 2.0, f32(id.y) + 0.5 - s.y / 2.0);
    let d = p / hd;
    let r2 = d.x * d.x + d.y * d.y;
    let f = (1.0 + k * r2 + k * 0.5 * r2 * r2) / max(pf(1u), 0.01);
    put(id, sample_clamped(A, s.x / 2.0 + d.x * f * hd, s.y / 2.0 + d.y * f * hd));
}

// 0: levels.
@compute @workgroup_size(8, 8)
fn posterize(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let p = here(id);
    if (p.a <= 0.0) { put(id, p); return; }
    let n = pf(0u) - 1.0;
    let c = round(clamp(p.rgb / p.a, vec3<f32>(0.0), vec3<f32>(1.0)) * n) / n;
    put(id, vec4<f32>(c * p.a, p.a));
}

// 0: amount.
@compute @workgroup_size(8, 8)
fn invert(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    put(id, vec4<f32>(s.rgb + (vec3<f32>(s.a) - s.rgb - s.rgb) * pf(0u), s.a));
}

// 0, 1: the band kept; 2: the bars' opacity.
@compute @workgroup_size(8, 8)
fn letterbox(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let yc = f32(id.y) + 0.5;
    if (yc >= pf(0u) && yc <= pf(1u)) { put(id, s); return; }
    put(id, s + (vec4<f32>(0.0, 0.0, 0.0, 1.0) - s) * pf(2u));
}

// Only the kept rectangle shows, its edges softened inwards. 0, 1: the left and right edges (x); 2, 3: the top and
// bottom (y); 4: the feather's width. As `effects::crop_coverage`.
@compute @workgroup_size(8, 8)
fn crop(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let x = f32(id.x) + 0.5;
    let y = f32(id.y) + 0.5;
    let d = min(min(x - pf(0u), pf(1u) - x), min(y - pf(2u), pf(3u) - y));
    let t = clamp((d + 0.5) / max(pf(4u), 1.0), 0.0, 1.0);
    put(id, here(id) * (t * t * (3.0 - 2.0 * t)));
}

// The picture moved into a bigger clear one. 0: the margin.
@compute @workgroup_size(8, 8)
fn pad(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let m = pi(0u);
    put(id, load_clear(A, i32(id.x) - m, i32(id.y) - m));
}

// The outline's colour where the grown picture covers. 0–2: colour.
@compute @workgroup_size(8, 8)
fn colourise(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let a = here(id).a;
    put(id, vec4<f32>(vec3<f32>(pf(0u), pf(1u), pf(2u)) * a, a));
}

// The line (A) over its glow (B, blurred), the glow strengthened, all of it weakened by the intensity.
// 0: the glow's strength, 1: intensity, 2: whether there is a glow.
@compute @workgroup_size(8, 8)
fn outline_under(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    var l = here(id);
    if (pu(2u) != 0u) {
        let p = textureLoad(B, vec2<i32>(id.xy), 0);
        var hz = vec4<f32>(0.0);
        if (p.a > 0.0) {
            let k = pf(0u);
            let a = min(p.a * k, 1.0);
            let s = a / p.a * k;
            hz = vec4<f32>(p.rgb * s, a);
        }
        l = l + hz * (1.0 - l.a);
    }
    let intensity = pf(1u);
    if (intensity < 1.0) { l = l * intensity; }
    put(id, l);
}

// The picture (A) over its outline (B, padded). 0: the margin.
@compute @workgroup_size(8, 8)
fn outline_over(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let m = pi(0u);
    let u = textureLoad(B, vec2<i32>(i32(id.x) + m, i32(id.y) + m), 0);
    put(id, s + u * (1.0 - s.a));
}

// MARK: HDR (render/hdr.rs, editor_core::hdr)

fn pq_decode_value(e: f32) -> f32 {
    let m1 = 2610.0 / 16384.0;
    let m2 = 2523.0 / 4096.0 * 128.0;
    let c1 = 3424.0 / 4096.0;
    let c2 = 2413.0 / 4096.0 * 32.0;
    let c3 = 2392.0 / 4096.0 * 32.0;
    let p = pow(clamp(e, 0.0, 1.0), 1.0 / m2);
    return 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), 1.0 / m1);
}

fn hlg_inverse_oetf(v: f32) -> f32 {
    let a = 0.17883277;
    let b = 1.0 - 4.0 * a;
    let c = 0.5 - a * log(4.0 * a);
    let x = max(v, 0.0);
    if (x <= 0.5) { return x * x / 3.0; }
    return (exp((x - c) / a) + b) / 12.0;
}

// `HdrToneMapping::curve`: the same below the knee, then rolled off towards 1.
fn tone_curve(x: f32, k: f32) -> f32 {
    if (x <= k) { return x; }
    if (k >= 1.0) { return 1.0; }
    return k + (1.0 - k) * (1.0 - exp(-(x - k) / (1.0 - k)));
}

// An HDR file's picture, read as Rec. 709 by the input pass, read again as what it is (`HdrSource::apply`).
// 0: transfer (0 SDR, 1 PQ, 2 HLG), 1: tone-mapped, 2: the knee, 4–6, 8–10, 12–14: the matrix into Rec. 709.
@compute @workgroup_size(8, 8)
fn hdr_in(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let a = s.a;
    if (a <= 0.0) { put(id, s); return; }
    let code = clamp(to_display3(s.rgb / a), vec3<f32>(0.0), vec3<f32>(1.0));
    var l: vec3<f32>;
    switch (pu(0u)) {
        case 1u: {
            l = vec3<f32>(pq_decode_value(code.r), pq_decode_value(code.g), pq_decode_value(code.b)) / 203.0;
        }
        case 2u: {
            let e = vec3<f32>(hlg_inverse_oetf(code.r), hlg_inverse_oetf(code.g), hlg_inverse_oetf(code.b));
            let ys = 0.2627 * e.r + 0.6780 * e.g + 0.0593 * e.b;
            l = e * (1000.0 * pow(max(ys, 0.0), 0.2) / 203.0);
        }
        default: { l = to_linear3(code); }
    }
    var rgb = max(vec3<f32>(dot(vec3<f32>(pf(4u), pf(5u), pf(6u)), l), dot(vec3<f32>(pf(8u), pf(9u), pf(10u)), l),
                            dot(vec3<f32>(pf(12u), pf(13u), pf(14u)), l)), vec3<f32>(0.0));
    if (pu(1u) != 0u) {
        let m = max(max(rgb.r, rgb.g), rgb.b);
        if (m > 0.0) { rgb = rgb * (tone_curve(m, pf(2u)) / m); }
    }
    put(id, vec4<f32>(rgb * a, a));
}

// MARK: Colour (render/color.rs)

fn lut_apply(rgb: vec3<f32>, base: u32, l: texture_3d<f32>) -> vec3<f32> {
    let n = pu(base);
    let last = f32(n - 1u);
    let dmin = vec3<f32>(pf(base + 1u), pf(base + 2u), pf(base + 3u));
    let dmax = vec3<f32>(pf(base + 4u), pf(base + 5u), pf(base + 6u));
    var p = clamp((rgb - dmin) / (dmax - dmin), vec3<f32>(0.0), vec3<f32>(1.0));
    // NaN to 0.
    p = select(vec3<f32>(0.0), p, p == p) * last;
    let off = pu(base + 7u);
    if (off != 0xffffffffu) {
        // A 1D table, in D.
        var out = vec3<f32>(0.0);
        for (var c = 0u; c < 3u; c++) {
            let i0 = min(u32(p[c]), n - 2u);
            let f = p[c] - f32(i0);
            let a = D[off + i0 * 3u + c];
            let b = D[off + (i0 + 1u) * 3u + c];
            out[c] = a + (b - a) * f;
        }
        return out;
    }
    let i0 = min(vec3<u32>(p), vec3<u32>(n - 2u));
    let f = p - vec3<f32>(i0);
    let i = vec3<i32>(i0);
    let c000 = textureLoad(l, i, 0).rgb;
    let c100 = textureLoad(l, i + vec3<i32>(1, 0, 0), 0).rgb;
    let c010 = textureLoad(l, i + vec3<i32>(0, 1, 0), 0).rgb;
    let c110 = textureLoad(l, i + vec3<i32>(1, 1, 0), 0).rgb;
    let c001 = textureLoad(l, i + vec3<i32>(0, 0, 1), 0).rgb;
    let c101 = textureLoad(l, i + vec3<i32>(1, 0, 1), 0).rgb;
    let c011 = textureLoad(l, i + vec3<i32>(0, 1, 1), 0).rgb;
    let c111 = textureLoad(l, i + vec3<i32>(1, 1, 1), 0).rgb;
    let c00 = mix(c000, c100, f.x);
    let c10 = mix(c010, c110, f.x);
    let c01 = mix(c001, c101, f.x);
    let c11 = mix(c011, c111, f.x);
    return mix(mix(c00, c10, f.y), mix(c01, c11, f.y), f.z);
}

fn table_at(off: u32, x: f32) -> f32 {
    var v = clamp(x, 0.0, 1.0);
    if (x != x) { v = 0.0; }
    let s = v * 1023.0;
    let i = min(u32(s), 1022u);
    let f = s - f32(i);
    return D[off + i] + (D[off + i + 1u] - D[off + i]) * f;
}

fn luma709(c: vec3<f32>) -> f32 { return c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722; }

fn ramp(x: f32, a: f32, b: f32) -> f32 {
    if (b <= a) { return select(0.0, 1.0, x >= a); }
    let t = clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn wheel(x0: f32, lift: f32, gamma: f32, gain: f32) -> f32 {
    var x = x0 * (1.0 + gain);
    x += lift * (1.0 - x);
    let p = exp2(-gamma);
    if (x < 0.0) { return -pow(-x, p); }
    return pow(x, p);
}

// The basic correction in linear light, then the grade on display values (`render::adjust`). The flags and
// numbers are laid out by `layer::colour_params`.
fn colour_basic(c0: vec3<f32>, flags: u32) -> vec3<f32> {
    var c = c0;
    // Basic.
    if ((flags & 1u) != 0u) { c = c * pf(1u); }
    if ((flags & 2u) != 0u) {
        let y = c.r * 0.2125 + c.g * 0.7154 + c.b * 0.0721;
        c = ((vec3<f32>(y) + (c - vec3<f32>(y)) * pf(3u)) - 0.5) * pf(2u) + 0.5;
    }
    if ((flags & 4u) != 0u) {
        c = vec3<f32>(dot(vec3<f32>(pf(4u), pf(5u), pf(6u)), c), dot(vec3<f32>(pf(8u), pf(9u), pf(10u)), c),
                      dot(vec3<f32>(pf(12u), pf(13u), pf(14u)), c));
    }
    return c;
}

// The grade before the creative section's sharpen: tone, match, look, creative (on display values).
fn grade_first(c0: vec3<f32>, flags: u32) -> vec3<f32> {
    var c = c0;
    if ((flags & 8192u) != 0u) {
        // Lumetri's tone (`color::ToneOps`): highlights, shadows, whites, blacks at D[t…t+3].
        let t = pu(16u);
        let y = clamp(luma709(c), 0.0, 1.0);
        let push = 0.25 * (D[t + 1u] * (1.0 - ramp(y, 0.0, 0.6)) + D[t] * ramp(y, 0.4, 1.0))
            + 0.15 * (D[t + 3u] * (1.0 - ramp(y, 0.0, 0.25)) + D[t + 2u] * ramp(y, 0.75, 1.0));
        c = c + vec3<f32>(push);
    }
    if ((flags & 16u) != 0u) { c = lut_apply(c, 48u, L0); }
    if ((flags & 32u) != 0u) {
        let looked = lut_apply(c, 56u, L1);
        c = c + (looked - c) * pf(15u);
    }
    if ((flags & 16384u) != 0u) {
        // The creative section (`color::CreativeOps`): vibrance, faded film, the shadow and highlight tints
        // (times their amounts) and the pivot, at D[k…k+8].
        let k = pu(17u);
        if (D[k] != 0.0) {
            let y = luma709(c);
            let v = max(1.0 + D[k] * (1.0 - hue_sat_turns(c).y), 0.0);
            c = vec3<f32>(y) + (c - vec3<f32>(y)) * v;
        }
        if (D[k + 1u] != 0.0) { c = c + (vec3<f32>(0.12) + c * 0.82 - c) * D[k + 1u]; }
        let st = vec3<f32>(D[k + 2u], D[k + 3u], D[k + 4u]);
        let ht = vec3<f32>(D[k + 5u], D[k + 6u], D[k + 7u]);
        let pivot = D[k + 8u];
        let y = clamp(luma709(c), 0.0, 1.0);
        c = c + (st * (1.0 - ramp(y, 0.0, 2.0 * pivot)) + ht * ramp(y, 2.0 * pivot - 1.0, 1.0));
    }
    return c;
}

// The grade after sharpen: curves, wheels, secondary (on display values).
// A hue curve's table at D[off…] read at a hue in degrees, wrapping (`color::hue_at`).
fn hue_table(off: u32, degrees: f32) -> f32 {
    let h = degrees / 360.0 * 1024.0;
    let i0 = min(u32(h), 1023u);
    let f = h - f32(i0);
    var i1 = i0 + 1u;
    if (i1 >= 1024u) { i1 = 0u; }
    return D[off + i0] + (D[off + i1] - D[off + i0]) * f;
}

// Turns a colour's hue round the grey axis by the angle with this cosine and sine (`color::rotate_hue`).
fn rotate_hue(c: vec3<f32>, ca: f32, sa: f32) -> vec3<f32> {
    let k = 1.0 / 3.0;
    let r3 = sqrt(k);
    let m0 = vec3<f32>(ca + (1.0 - ca) * k, k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa);
    let m1 = vec3<f32>(k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca), k * (1.0 - ca) - r3 * sa);
    let m2 = vec3<f32>(k * (1.0 - ca) - r3 * sa, k * (1.0 - ca) + r3 * sa, ca + k * (1.0 - ca));
    return vec3<f32>(dot(m0, c), dot(m1, c), dot(m2, c));
}

// Curves and wheels (`GradeOps::curves_and_wheels`). The curve tables at D[7…]: luma, red, green, blue, then hue vs
// saturation, hue vs hue, hue vs luma, luma vs saturation, saturation vs saturation, 1024 each.
fn grade_curves_wheels(c0: vec3<f32>, flags: u32) -> vec3<f32> {
    var c = c0;
    let cur = pu(7u);
    if ((flags & 64u) != 0u) {
        let y = luma709(c);
        c = c + vec3<f32>(table_at(cur, y) - y);
    }
    if ((flags & 128u) != 0u) {
        c = vec3<f32>(table_at(cur + 1024u, c.r), table_at(cur + 2048u, c.g), table_at(cur + 3072u, c.b));
    }
    // The hue and saturation curves read the colour as it comes out of the RGB curves: saturation, hue, brightness.
    if ((flags & (256u | 65536u | 131072u | 262144u | 524288u)) != 0u) {
        let hs = hue_sat_turns(c);
        let deg = hs.x * 60.0;
        let y = luma709(c);
        var k = 1.0;
        if ((flags & 256u) != 0u) { k *= hue_table(cur + 4096u, deg); }
        if ((flags & 262144u) != 0u) { k *= table_at(cur + 7168u, y); }
        if ((flags & 524288u) != 0u) { k *= table_at(cur + 8192u, hs.y); }
        if (k != 1.0) { c = vec3<f32>(y) + (c - vec3<f32>(y)) * k; }
        if ((flags & 65536u) != 0u) {
            let turn = radians((hue_table(cur + 5120u, deg) - 1.0) * 180.0);
            if (turn != 0.0) { c = rotate_hue(c, cos(turn), sin(turn)); }
        }
        if ((flags & 131072u) != 0u) {
            c = c + vec3<f32>((hue_table(cur + 6144u, deg) - 1.0) * 0.5 * clamp(hs.y, 0.0, 1.0));
        }
    }
    if ((flags & 512u) != 0u) {
        c = vec3<f32>(wheel(c.r, pf(20u), pf(24u), pf(28u)), wheel(c.g, pf(21u), pf(25u), pf(29u)),
                      wheel(c.b, pf(22u), pf(26u), pf(30u)));
    }
    return c;
}

// The secondaries' settings are in D from 32, 20 numbers each (`secondary_table` in layer.rs); 33 their number.
fn sec(i: u32, k: u32) -> f32 { return D[pu(32u) + i * 20u + k]; }

// Secondary i's key, 0…1 (`SecondaryOps::mask`).
fn secondary_mask(c: vec3<f32>, i: u32) -> f32 {
    let hs = hue_sat_turns(c);
    let hue = hs.x * 60.0;
    var d = abs(hue - sec(i, 0u)) % 360.0;
    d = min(d, 360.0 - d);
    let mh = 1.0 - ramp(d, sec(i, 1u), sec(i, 1u) + sec(i, 2u));
    let sl = sec(i, 3u);
    let shi = sec(i, 4u);
    let ss = sec(i, 5u);
    let ms = ramp(hs.y, sl - ss, sl) * (1.0 - ramp(hs.y, shi, shi + ss));
    let y = luma709(c);
    let ll = sec(i, 6u);
    let lh = sec(i, 7u);
    let ls = sec(i, 8u);
    let ml = ramp(y, ll - ls, ll) * (1.0 - ramp(y, lh, lh + ls));
    let m = mh * ms * ml;
    if (sec(i, 16u) != 0.0) { return 1.0 - m; }
    return m;
}

// Secondary i with its key given (`SecondaryOps::apply_with`).
fn secondary_apply(c: vec3<f32>, i: u32, m: f32) -> vec3<f32> {
    if (sec(i, 17u) != 0.0) {
        switch (u32(sec(i, 18u))) {
            case 1u: { return c * m; }
            case 2u: { return vec3<f32>(m); }
            default: { let y = luma709(c); return vec3<f32>(y) + (c - vec3<f32>(y)) * m; }
        }
    }
    let t = rotate_hue(c, sec(i, 9u), sec(i, 10u));
    let y2 = luma709(t);
    var changed = vec3<f32>(y2) + (t - vec3<f32>(y2)) * sec(i, 11u) + sec(i, 12u);
    let contrast = sec(i, 13u);
    if (contrast != 0.0) { changed = (changed - 0.5) * (1.0 + contrast) + 0.5; }
    let tp = sec(i, 14u);
    let tn = sec(i, 15u);
    if (tp != 0.0 || tn != 0.0) { changed = changed + vec3<f32>(0.1 * tp + 0.05 * tn, -0.1 * tn, -0.1 * tp + 0.05 * tn); }
    return c + (changed - c) * m;
}

// The grade after sharpen: curves, wheels, the secondaries in order, each keyed on the colour the ones before
// it gave (on display values).
fn grade_second(c0: vec3<f32>, flags: u32) -> vec3<f32> {
    var c = grade_curves_wheels(c0, flags);
    if ((flags & 1024u) != 0u) {
        for (var i = 0u; i < pu(33u); i++) { c = secondary_apply(c, i, secondary_mask(c, i)); }
    }
    return c;
}

// The clip's colour (`render::adjust_keeping`). 18: the stage: 0 all of it; 1 up to the creative section, giving
// premultiplied display values for sharpen (`grade_detail`); 2 the rest from those (A), the light above white
// worked out again from the colour before (B). With a secondary's key blurred, the secondaries go one at a time:
// 3 curves and wheels from A; 4 the key of secondary 34 from A (in every channel); 5 secondary 34 on A, keyed by
// B's when 35 is 1, else by its own; 6 from A back to light, the light above white from B.
@compute @workgroup_size(8, 8)
fn colour(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let a = s.a;
    let flags = pu(0u);
    let stage = pu(18u);
    if (stage == 4u) {
        var m = 0.0;
        if (a > 0.0) { m = secondary_mask(s.rgb / a, pu(34u)); }
        put(id, vec4<f32>(m));
        return;
    }
    if (a <= 0.0) { put(id, s); return; }
    let keep = (flags & 32768u) != 0u;
    if (stage == 3u) { put(id, vec4<f32>(grade_curves_wheels(s.rgb / a, flags) * a, a)); return; }
    if (stage == 5u) {
        let i = pu(34u);
        let c = s.rgb / a;
        var k = 0.0;
        if (pu(35u) == 1u) { k = clamp(textureLoad(B, vec2<i32>(id.xy), 0).r, 0.0, 1.0); } else { k = secondary_mask(c, i); }
        put(id, vec4<f32>(secondary_apply(c, i, k) * a, a));
        return;
    }
    if (stage == 2u || stage == 6u) {
        var c = s.rgb / a;
        if (stage == 2u) { c = grade_second(c, flags); }
        var above = vec3<f32>(0.0);
        if (keep) {
            let b = textureLoad(B, vec2<i32>(id.xy), 0);
            above = max(colour_basic(b.rgb / b.a, flags) - vec3<f32>(1.0), vec3<f32>(0.0));
        }
        put(id, vec4<f32>((to_linear3(c) + above) * a, a));
        return;
    }
    var c = colour_basic(s.rgb / a, flags);
    if ((flags & 8u) != 0u) {
        // An HDR picture drawn for HDR: the grade works on the light up to white, what is above is added back.
        var above = vec3<f32>(0.0);
        if (keep) { above = max(c - vec3<f32>(1.0), vec3<f32>(0.0)); c = min(c, vec3<f32>(1.0)); }
        c = grade_first(to_display3(c), flags);
        if (stage == 1u) { put(id, vec4<f32>(c * a, a)); return; }
        c = to_linear3(grade_second(c, flags)) + above;
    }
    put(id, vec4<f32>(c * a, a));
}

// The creative section's sharpen (`render::grade_detail`, the iPad's `gradeDetail`) on premultiplied display
// values: 0 the amount.
@compute @workgroup_size(8, 8)
fn grade_detail(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    if (s.a <= 0.0) { put(id, s); return; }
    let m = size_of(A) - vec2<i32>(1);
    let p = vec2<i32>(id.xy);
    let l = textureLoad(A, clamp(p - vec2<i32>(1, 0), vec2<i32>(0), m), 0);
    let r = textureLoad(A, clamp(p + vec2<i32>(1, 0), vec2<i32>(0), m), 0);
    let u = textureLoad(A, clamp(p - vec2<i32>(0, 1), vec2<i32>(0), m), 0);
    let d = textureLoad(A, clamp(p + vec2<i32>(0, 1), vec2<i32>(0), m), 0);
    let sum = 4.0 * s + l + r + u + d;
    put(id, vec4<f32>(s.rgb + pf(0u) * (s.rgb - sum.rgb * (s.a / sum.a)), s.a));
}

// The grade's vignette (`render::grade_on_picture`, `GradeVignette`): 0 amount, 1 midpoint, 2 roundness, 3 feather,
// 4 the picture's width over its height, 5 keep the light above white (HDR drawn for HDR).
@compute @workgroup_size(8, 8)
fn grade_vignette(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    let a = s.a;
    if (a <= 0.0) { put(id, s); return; }
    let size = vec2<f32>(textureDimensions(dst));
    let x = (f32(id.x) + 0.5) / size.x - 0.5;
    let y = (f32(id.y) + 0.5) / size.y - 0.5;
    let round = pf(2u);
    let xs = abs(x) * 2.0 * (1.0 + (pf(4u) - 1.0) * max(round, 0.0));
    let ys = abs(y) * 2.0;
    let p = 2.0 * pow(4.0, max(-round, 0.0));
    // pow of 0 isn't defined everywhere: 0 by hand.
    let sum = select(0.0, pow(xs, p), xs > 0.0) + select(0.0, pow(ys, p), ys > 0.0);
    let d = select(0.0, pow(sum, 1.0 / p), sum > 0.0);
    let r = 0.3 + 0.7 * pf(1u);
    let soft = max(pf(3u), 0.01);
    let k = ramp(d, r - soft / 2.0, r + soft / 2.0) * pf(0u);
    if (k == 0.0) { put(id, s); return; }
    var c = s.rgb / a;
    var above = vec3<f32>(0.0);
    if (pu(5u) != 0u) { above = max(c - vec3<f32>(1.0), vec3<f32>(0.0)); c = min(c, vec3<f32>(1.0)); }
    c = to_display3(c);
    if (k < 0.0) { c = c * (1.0 + k); } else { c = c + (vec3<f32>(1.0) - c) * k; }
    put(id, vec4<f32>((to_linear3(c) + above) * a, a));
}

// MARK: Masks (render/masks.rs)

// One mask's cover at a point (`masks::coverage`); its numbers at D[o…o+11].
fn coverage(o: u32, x: f32, y: f32) -> f32 {
    let dx = x - D[o + 2u];
    let dy = -(y - D[o + 3u]);
    let hx = D[o + 4u];
    let hy = D[o + 5u];
    let si = D[o + 6u];
    let co = D[o + 7u];
    let soft = D[o + 8u];
    let px = dx * co - dy * si;
    let py = dx * si + dy * co;
    var distance: f32;
    if (hx <= 0.0 || hy <= 0.0) {
        distance = 1.0e6;
    } else if (D[o] != 0.0) {
        let k0 = length(vec2<f32>(px / hx, py / hy));
        let k1 = length(vec2<f32>(px / (hx * hx), py / (hy * hy)));
        if (k1 > 0.0) { distance = k0 * (k0 - 1.0) / k1; } else { distance = -min(hx, hy); }
    } else {
        let r = D[o + 9u] * min(hx, hy);
        let qx = abs(px) - (hx - r);
        let qy = abs(py) - (hy - r);
        distance = length(vec2<f32>(max(qx, 0.0), max(qy, 0.0))) + min(max(qx, qy), 0.0) - r;
    }
    let t = clamp((distance + soft * 0.5) / soft, 0.0, 1.0);
    return (1.0 - t * t * (3.0 - 2.0 * t)) * D[o + 10u];
}

// What a set of masks shows (`masks::shown`). Masks at D[off], `count` of them, shown ones first.
fn shown(off: u32, count: u32, start: f32, id: vec3<u32>) -> f32 {
    var a = start;
    let x = f32(id.x) + 0.5;
    let y = f32(id.y) + 0.5;
    for (var i = 0u; i < count; i++) {
        let o = off + i * 12u;
        let cover = coverage(o, x, y);
        if (D[o + 1u] != 0.0) { a = a * (1.0 - cover); } else { a = max(a, cover); }
    }
    return a;
}

// The cutting masks. 0: their start in D, 1: how many, 2: the value before the first.
@compute @workgroup_size(8, 8)
fn mask_cut(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, here(id) * shown(pu(0u), pu(1u), pf(2u), id));
}

// A blurring or pixelating mask: the hidden copy (B) where it covers. 0: its start in D, 2: the value before it.
@compute @workgroup_size(8, 8)
fn mask_redact(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let k = shown(pu(0u), 1u, pf(2u), id);
    let h = textureLoad(B, vec2<i32>(id.xy), 0);
    put(id, h * k + here(id) * (1.0 - k));
}

// MARK: Remove background (render/effects.rs `remove_background`)

// The subject mask (B, one channel, 255 the subject) stretched over the picture as `cutout::Matte::sample` does,
// in every channel.
@compute @workgroup_size(8, 8)
fn subject_stretch(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = size_of(B);
    let o = vec2<f32>(textureDimensions(dst));
    let fx = clamp(((f32(id.x) + 0.5) / o.x) * f32(s.x) - 0.5, 0.0, f32(s.x - 1));
    let fy = clamp(((f32(id.y) + 0.5) / o.y) * f32(s.y) - 0.5, 0.0, f32(s.y - 1));
    let x0 = i32(fx);
    let y0 = i32(fy);
    let x1 = min(x0 + 1, s.x - 1);
    let y1 = min(y0 + 1, s.y - 1);
    let ax = fx - f32(x0);
    let ay = fy - f32(y0);
    let g00 = textureLoad(B, vec2<i32>(x0, y0), 0).r;
    let g10 = textureLoad(B, vec2<i32>(x1, y0), 0).r;
    let g01 = textureLoad(B, vec2<i32>(x0, y1), 0).r;
    let g11 = textureLoad(B, vec2<i32>(x1, y1), 0).r;
    let top = g00 * (1.0 - ax) + g10 * ax;
    let bottom = g01 * (1.0 - ax) + g11 * ax;
    let k = top * (1.0 - ay) + bottom * ay;
    put(id, vec4<f32>(k));
}

// The picture (A) where the mask (B) keeps it, and behind it the blurred copy (C) when 0 is 1, else the colour 1…4
// (clear for see-through).
@compute @workgroup_size(8, 8)
fn subject_mix(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let k = clamp(textureLoad(B, vec2<i32>(id.xy), 0).a, 0.0, 1.0);
    var back = vec4<f32>(pf(1u), pf(2u), pf(3u), pf(4u));
    if (pu(0u) == 1u) { back = textureLoad(C, vec2<i32>(id.xy), 0); }
    put(id, here(id) * k + back * (1.0 - k));
}

// MARK: Placing (render/place.rs)

// Half the size each way (`Image::halved`).
@compute @workgroup_size(8, 8)
fn halve(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = size_of(A);
    let x0 = min(2 * i32(id.x), s.x - 1);
    let y0 = min(2 * i32(id.y), s.y - 1);
    let x1 = min(2 * i32(id.x) + 1, s.x - 1);
    let y1 = min(2 * i32(id.y) + 1, s.y - 1);
    let a = textureLoad(A, vec2<i32>(x0, y0), 0);
    let b = textureLoad(A, vec2<i32>(x1, y0), 0);
    let c = textureLoad(A, vec2<i32>(x0, y1), 0);
    let d = textureLoad(A, vec2<i32>(x1, y1), 0);
    put(id, (a + b + c + d) * 0.25);
}

// One copy of a placed picture (A) added, weighted, to what is there (B). 0: moved by whole pixels, 1: weight,
// 2: add to B, 3, 4: the whole-pixel move; 4–9 the inverse placement; 12–15: the area drawn.
@compute @workgroup_size(8, 8)
fn place(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    var p = vec4<f32>(0.0);
    if (pu(2u) != 0u) { p = textureLoad(B, vec2<i32>(id.xy), 0); }
    let weight = pf(1u);
    if (pu(0u) != 0u) {
        let s = load_clear(A, i32(id.x) - pi(3u), i32(id.y) - pi(11u));
        put(id, p + s * weight);
        return;
    }
    let x = i32(id.x);
    let y = i32(id.y);
    if (x < pi(12u) || x >= pi(14u) || y < pi(13u) || y >= pi(15u)) { put(id, p); return; }
    let fx = f32(id.x) + 0.5;
    let fy = f32(id.y) + 0.5;
    let u = pf(4u) * fx + pf(5u) * fy + pf(8u);
    let v = pf(6u) * fx + pf(7u) * fy + pf(9u);
    put(id, p + sample_clear(A, u, v) * weight);
}

// MARK: Transitions (render/transitions.rs, export/driver.rs)

// 0: strength, 1: reach, 4–6: the first light's centre and radius, 8–10 its colour, 12–14 and 16–18 the second's.
@compute @workgroup_size(8, 8)
fn light_leak(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let pic = here(id);
    if (pic.a <= 0.0) { put(id, pic); return; }
    let p = vec2<f32>(f32(id.x) + 0.5, f32(id.y) + 0.5);
    let strength = pf(0u);
    let reach = pf(1u);
    var l: array<vec4<f32>, 2>;
    for (var i = 0u; i < 2u; i++) {
        let b = 4u + i * 8u;
        let t = clamp(length(p - vec2<f32>(pf(b), pf(b + 1u))) / (pf(b + 2u) * reach), 0.0, 1.0);
        let a = strength * (1.0 - t);
        l[i] = vec4<f32>(vec3<f32>(pf(b + 4u), pf(b + 5u), pf(b + 6u)) * a, a);
    }
    let leak = l[0] + l[1] - l[0] * l[1];
    put(id, (leak + pic - leak * pic) * pic.a);
}

// 0: progress, 1: softness.
@compute @workgroup_size(8, 8)
fn luma_fade(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = here(id);
    if (s.a <= 0.0) { put(id, s); return; }
    let luma = (s.r * 0.2126 + s.g * 0.7152 + s.b * 0.0722) / s.a;
    let soft = pf(1u);
    let edge = 1.0 - pf(0u) * (1.0 + soft);
    let t = clamp((luma - edge) / soft, 0.0, 1.0);
    put(id, s * (t * t * (3.0 - 2.0 * t)));
}

// A dip, a wipe and the layer's strength (`driver::dip`, `driver::wipe`, opacity). 0: dip?, 1: its colour,
// 2: how much, 3: only where shown, 4–7: the dip's area, 8: wipe?, 9, 10: the wipe's edges, 11: strength.
@compute @workgroup_size(8, 8)
fn finish(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    var p = here(id);
    let x = i32(id.x);
    let y = i32(id.y);
    if (pu(0u) != 0u && x >= pi(4u) && x < pi(6u) && y >= pi(5u) && y < pi(7u)) {
        let white = pf(1u);
        let k = pf(2u);
        if (pu(3u) != 0u) {
            p = vec4<f32>(vec3<f32>(white * k * p.a) + p.rgb * (1.0 - k), p.a);
        } else {
            p = vec4<f32>(vec3<f32>(white * k) + p.rgb * (1.0 - k), k + p.a * (1.0 - k));
        }
    }
    if (pu(8u) != 0u) {
        let c = f32(id.x) + 0.5;
        if (!(c >= pf(9u) && c < pf(10u))) { p = vec4<f32>(0.0); }
    }
    put(id, p * pf(11u));
}

// MARK: Blending (render/blend.rs)

fn hard_light(s: f32, b: f32) -> f32 {
    if (s <= 0.5) { return b * 2.0 * s; }
    let t = 2.0 * s - 1.0;
    return b + t - b * t;
}

fn soft_light(s: f32, b: f32) -> f32 {
    if (s <= 0.5) { return b - (1.0 - 2.0 * s) * b * (1.0 - b); }
    var d: f32;
    if (b <= 0.25) { d = ((16.0 * b - 12.0) * b + 4.0) * b; } else { d = sqrt(b); }
    return b + (2.0 * s - 1.0) * (d - b);
}

fn dodge(s: f32, b: f32) -> f32 {
    if (b <= 0.0) { return 0.0; }
    if (s >= 1.0) { return 1.0; }
    return min(b / (1.0 - s), 1.0);
}

fn burn(s: f32, b: f32) -> f32 {
    if (b >= 1.0) { return 1.0; }
    if (s <= 0.0) { return 0.0; }
    return 1.0 - min((1.0 - b) / s, 1.0);
}

fn lum(c: vec3<f32>) -> f32 { return 0.3 * c.r + 0.59 * c.g + 0.11 * c.b; }

fn clip_colour(c: vec3<f32>) -> vec3<f32> {
    let l = lum(c);
    let n = min(min(c.r, c.g), c.b);
    let x = max(max(c.r, c.g), c.b);
    var o = c;
    if (n < 0.0 && l - n > 0.0) { o = vec3<f32>(l) + (o - vec3<f32>(l)) * l / (l - n); }
    if (x > 1.0 && x - l > 0.0) { o = vec3<f32>(l) + (o - vec3<f32>(l)) * (1.0 - l) / (x - l); }
    return o;
}

fn set_lum(c: vec3<f32>, l: f32) -> vec3<f32> { return clip_colour(c + vec3<f32>(l - lum(c))); }

fn sat(c: vec3<f32>) -> f32 { return max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b); }

fn set_sat(c: vec3<f32>, s: f32) -> vec3<f32> {
    let mx = max(max(c.r, c.g), c.b);
    let mn = min(min(c.r, c.g), c.b);
    if (mx <= mn) { return vec3<f32>(0.0); }
    return (c - vec3<f32>(mn)) * s / (mx - mn);
}

// The modes in `gpu::blend_code`'s order.
fn blend_mix(cs: vec3<f32>, cb: vec3<f32>, mode: u32) -> vec3<f32> {
    switch (mode) {
        case 2u: { return cs * cb; }
        case 3u: { return cs + cb - cs * cb; }
        case 4u: { return vec3<f32>(hard_light(cb.r, cs.r), hard_light(cb.g, cs.g), hard_light(cb.b, cs.b)); }
        case 5u: { return vec3<f32>(soft_light(cs.r, cb.r), soft_light(cs.g, cb.g), soft_light(cs.b, cb.b)); }
        case 6u: { return vec3<f32>(hard_light(cs.r, cb.r), hard_light(cs.g, cb.g), hard_light(cs.b, cb.b)); }
        case 7u: { return min(cs, cb); }
        case 8u: { return max(cs, cb); }
        case 9u: { return vec3<f32>(dodge(cs.r, cb.r), dodge(cs.g, cb.g), dodge(cs.b, cb.b)); }
        case 10u: { return vec3<f32>(burn(cs.r, cb.r), burn(cs.g, cb.g), burn(cs.b, cb.b)); }
        case 11u: { return abs(cs - cb); }
        case 12u: { return cs + cb - 2.0 * cs * cb; }
        case 13u: { return set_lum(set_sat(cs, sat(cb)), lum(cb)); }
        case 14u: { return set_lum(set_sat(cb, sat(cs)), lum(cb)); }
        case 15u: { return set_lum(cs, lum(cb)); }
        case 16u: { return set_lum(cb, lum(cs)); }
        default: { return cs; }
    }
}

fn blend_pixel(s: vec4<f32>, b: vec4<f32>, mode: u32) -> vec4<f32> {
    let sa = s.a;
    let ba = b.a;
    if (mode == 0u) { return s + b * (1.0 - sa); }
    if (mode == 1u) { return vec4<f32>(s.rgb + b.rgb, min(sa + ba, 1.0)); }
    if (sa <= 0.0) { return b; }
    if (ba <= 0.0) { return s; }
    let cs = clamp(s.rgb / sa, vec3<f32>(0.0), vec3<f32>(1.0));
    let cb = clamp(b.rgb / ba, vec3<f32>(0.0), vec3<f32>(1.0));
    let both = sa * ba;
    let c = (1.0 - ba) * s.rgb + (1.0 - sa) * b.rgb + both * blend_mix(cs, cb, mode);
    return vec4<f32>(c, sa + ba - both);
}

// The layer (A) over the canvas (B). 0: mode, 4–7: the area the layer covers.
@compute @workgroup_size(8, 8)
fn blend(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let b = textureLoad(B, vec2<i32>(id.xy), 0);
    let x = i32(id.x);
    let y = i32(id.y);
    if (x < pi(4u) || x >= pi(6u) || y < pi(5u) || y >= pi(7u)) { put(id, b); return; }
    let s = here(id);
    let mode = pu(0u);
    if (s.a <= 0.0 && mode != 1u) { put(id, b); return; }
    put(id, blend_pixel(s, b, mode));
}

// The canvas filled (0–3: the colour).
@compute @workgroup_size(8, 8)
fn fill(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, vec4<f32>(pf(0u), pf(1u), pf(2u), pf(3u)));
}

// Radiant glow (render/radiant_glow.rs, step by step). Positions: pixel middles at whole numbers.

fn rg_read(t: texture_2d<f32>, x: f32, y: f32) -> vec4<f32> { return sample_clamped(t, x + 0.5, y + 0.5); }

fn rg_luma(c: vec3<f32>) -> f32 { return dot(c, vec3<f32>(0.2126, 0.7152, 0.0722)); }

// The bright part of a straight colour: 1 threshold, 2 knee, 3 luminance only.
fn rg_bright(c: vec3<f32>) -> vec3<f32> {
    var b = max(c.r, max(c.g, c.b));
    if (pu(3u) != 0u) { b = rg_luma(c); }
    if (b <= 1e-5) { return vec3<f32>(0.0); }
    let t = pf(1u);
    let k = pf(2u);
    var soft = 0.0;
    if (k > 0.0) { let s = clamp(b - t + k, 0.0, 2.0 * k); soft = s * s / (4.0 * k); }
    let kept = max(soft, b - t) / b;
    if (pu(3u) != 0u) { return vec3<f32>(b * kept); }
    return max(c, vec3<f32>(0.0)) * kept;
}

fn rg_tap(x: f32, y: f32) -> vec4<f32> {
    let p = rg_read(A, x, y);
    if (pu(0u) == 0u) { return p; }
    if (p.a <= 0.0) { return vec4<f32>(0.0); }
    return vec4<f32>(rg_bright(p.rgb / p.a) * p.a, 0.0);
}

// A halving of A with the 13-tap filter; 0: the first (A is the picture: its bright part is taken).
@compute @workgroup_size(8, 8)
fn rg_down(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(textureDimensions(A));
    let d = vec2<f32>(dst_size());
    let c = (vec2<f32>(id.xy) + 0.5) * s / d - 0.5;
    var o = rg_tap(c.x, c.y) * 0.125;
    o += (rg_tap(c.x - 1.0, c.y - 1.0) + rg_tap(c.x + 1.0, c.y - 1.0) + rg_tap(c.x - 1.0, c.y + 1.0) + rg_tap(c.x + 1.0, c.y + 1.0)) * 0.125;
    o += (rg_tap(c.x - 2.0, c.y - 2.0) + rg_tap(c.x + 2.0, c.y - 2.0) + rg_tap(c.x - 2.0, c.y + 2.0) + rg_tap(c.x + 2.0, c.y + 2.0)) * 0.03125;
    o += (rg_tap(c.x, c.y - 2.0) + rg_tap(c.x, c.y + 2.0) + rg_tap(c.x - 2.0, c.y) + rg_tap(c.x + 2.0, c.y)) * 0.0625;
    put(id, o);
}

// The widest level × its weight (0).
@compute @workgroup_size(8, 8)
fn rg_scale(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    put(id, here(id) * pf(0u));
}

fn rg_tent(t: texture_2d<f32>, x: f32, y: f32) -> vec4<f32> {
    var o = vec4<f32>(0.0);
    for (var j = -1; j <= 1; j++) {
        for (var i = -1; i <= 1; i++) {
            let w = (0.5 - 0.25 * abs(f32(i))) * (0.5 - 0.25 * abs(f32(j)));
            o += rg_read(t, x + f32(i), y + f32(j)) * w;
        }
    }
    return o;
}

// The sum so far (A, smaller) brought up to this level, plus this level (B) × its weight (0).
@compute @workgroup_size(8, 8)
fn rg_up(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let s = vec2<f32>(textureDimensions(A));
    let d = vec2<f32>(dst_size());
    let c = (vec2<f32>(id.xy) + 0.5) * s / d - 0.5;
    put(id, rg_tent(A, c.x, c.y) + textureLoad(B, vec2<i32>(id.xy), 0) * pf(0u));
}

// The glow (B, level 1) over the picture (A): 0 gain, 1 chromatic, 2 saturation, 3–5 tint, 6 tint amount, 7 glow
// only, 8 screen.
@compute @workgroup_size(8, 8)
fn rg_compose(@builtin(global_invocation_id) id: vec3<u32>) {
    if (outside(id)) { return; }
    let d = vec2<f32>(dst_size());
    let s = vec2<f32>(textureDimensions(B));
    let p = vec2<f32>(id.xy);
    var g: vec3<f32>;
    let ch = pf(1u);
    if (ch > 0.0) {
        let mid = (d - 1.0) / 2.0;
        let ks = vec3<f32>(1.0 - 0.05 * ch, 1.0, 1.0 + 0.05 * ch);
        for (var k = 0; k < 3; k++) {
            let q = mid + (p - mid) * ks[k];
            let c = (q + 0.5) * s / d - 0.5;
            g[k] = rg_read(B, c.x, c.y)[k];
        }
    } else {
        let c = (p + 0.5) * s / d - 0.5;
        g = rg_read(B, c.x, c.y).rgb;
    }
    g *= pf(0u);
    let y = rg_luma(g);
    g = vec3<f32>(y) + (g - vec3<f32>(y)) * pf(2u);
    let tint = vec3<f32>(pf(3u), pf(4u), pf(5u));
    if (pf(6u) > 0.0) { g += (y * tint / max(rg_luma(tint), 1e-5) - g) * pf(6u); }
    g = max(g, vec3<f32>(0.0));
    if (pu(7u) != 0u) { put(id, vec4<f32>(g, 1.0)); return; }
    let src = here(id);
    let a = max(src.a, min(1.0, max(g.r, max(g.g, g.b))));
    var rgb = src.rgb + g;
    if (pu(8u) != 0u) { rgb = src.rgb + g * (1.0 - min(src.rgb, vec3<f32>(1.0))); }
    put(id, vec4<f32>(rgb, a));
}
