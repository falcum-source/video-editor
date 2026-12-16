//! Scopes and colour measuring, as the iPad has them (ColorScopes.swift): the waveform, the RGB parade, the
//! vectorscope and the histogram of a frame, and "Auto" and "Match to" (analysis.rs). The same numbers as Swift's:
//! the tests compare them with ones the Swift core worked out (swift_fixture.json).
//!
//! Frames are shrunk first (`FramePixels::shrink`, as the iPad shrinks them on the graphics chip), and the counting
//! is shared between the processor's cores, so a scope of a 4K frame costs about a millisecond.

pub mod analysis;

use rayon::prelude::*;

/// A small 8-bit picture to analyse: 4 bytes a pixel.
#[derive(Clone, Debug, PartialEq)]
pub struct FramePixels {
    pub width: usize,
    pub height: usize,
    pub bytes_per_row: usize,
    pub layout: Layout,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Layout {
    Rgba,
    // The iPad's decoder gives BGRA; the one here gives RGBA, so only the tests use it.
    #[allow(dead_code)]
    Bgra,
}

/// The widest frame the scopes look at: more columns than a scope panel has pixels gains nothing.
pub const SCOPE_WIDTH: usize = 320;
/// Rows of the waveforms and sides of the vectorscope the colour panel shows.
pub const SCOPE_LEVELS: usize = 128;
pub const SCOPE_VECTOR: usize = 128;

impl FramePixels {
    pub fn rgba(width: usize, height: usize, bytes: Vec<u8>) -> FramePixels {
        FramePixels { width, height, bytes_per_row: width * 4, layout: Layout::Rgba, bytes }
    }

    /// Whether the bytes hold the whole picture (else nothing is measured, as in Swift).
    fn is_whole(&self) -> bool {
        self.width > 0 && self.height > 0 && self.bytes_per_row >= self.width * 4
            && self.bytes.len() >= (self.height - 1) * self.bytes_per_row + self.width * 4
    }

    /// One row's pixels as (red, green, blue).
    #[inline]
    fn row(&self, y: usize) -> impl Iterator<Item = (usize, usize, usize)> + '_ {
        let (ri, bi) = if self.layout == Layout::Rgba { (0, 2) } else { (2, 0) };
        let start = y * self.bytes_per_row;
        self.bytes[start..start + self.width * 4].as_chunks::<4>().0.iter().map(move |p| (p[ri] as usize, p[1] as usize, p[bi] as usize))
    }

    /// Every pixel as (red, green, blue), row by row from the top.
    pub fn pixels(&self) -> impl Iterator<Item = (usize, usize, usize)> + '_ {
        let rows = if self.is_whole() { self.height } else { 0 };
        (0..rows).flat_map(move |y| self.row(y))
    }

    /// The frame at most `max_width` wide (its shape kept), each pixel the average of the ones it covers. A frame
    /// that is small enough already is only copied into RGBA order.
    pub fn shrink(width: usize, height: usize, rgba: &[u8], max_width: usize) -> FramePixels {
        if width == 0 || height == 0 || rgba.len() < width * height * 4 { return FramePixels::rgba(0, 0, vec![]); }
        let w = width.min(max_width.max(1));
        let h = ((height * w + width / 2) / width).max(1);
        if w == width && h == height { return FramePixels::rgba(width, height, rgba[..width * height * 4].to_vec()); }
        let mut out = vec![0u8; w * h * 4];
        out.par_chunks_mut(w * 4).enumerate().for_each(|(oy, row)| {
            let (y0, y1) = (oy * height / h, ((oy + 1) * height / h).max(oy * height / h + 1));
            for ox in 0..w {
                let (x0, x1) = (ox * width / w, ((ox + 1) * width / w).max(ox * width / w + 1));
                let mut sum = [0u32; 4];
                for y in y0..y1 {
                    let line = &rgba[(y * width + x0) * 4..(y * width + x1) * 4];
                    for p in line.as_chunks::<4>().0 {
                        for c in 0..4 { sum[c] += p[c] as u32; }
                    }
                }
                let n = ((y1 - y0) * (x1 - x0)) as u32;
                for c in 0..4 { row[ox * 4 + c] = ((sum[c] + n / 2) / n) as u8; }
            }
        });
        FramePixels::rgba(w, h, out)
    }
}

/// The scopes a colour panel can show.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum ScopeKind { #[default] Waveform, Parade, Vectorscope, Histogram }

impl ScopeKind {
    pub const ALL: [ScopeKind; 4] = [ScopeKind::Waveform, ScopeKind::Parade, ScopeKind::Vectorscope, ScopeKind::Histogram];

    pub fn title(self) -> &'static str {
        match self {
            ScopeKind::Waveform => "Waveform",
            ScopeKind::Parade => "RGB parade",
            ScopeKind::Vectorscope => "Vectorscope",
            ScopeKind::Histogram => "Histogram",
        }
    }
}

/// Counts on a grid: `width` × `height` cells, row 0 at the top.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ScopeGrid {
    pub width: usize,
    pub height: usize,
    pub counts: Vec<u32>,
}

impl ScopeGrid {
    pub fn new(width: usize, height: usize) -> ScopeGrid { ScopeGrid { width, height, counts: vec![0; width * height] } }

    #[inline]
    fn add(&mut self, x: usize, y: usize) {
        let c = &mut self.counts[y * self.width + x];
        *c = c.wrapping_add(1);
    }

    fn merge(mut self, other: ScopeGrid) -> ScopeGrid {
        for (a, b) in self.counts.iter_mut().zip(other.counts) { *a = a.wrapping_add(b); }
        self
    }

    /// 0…1 per cell for drawing: brighter where more pixels land, on a curve so a few pixels still show.
    pub fn intensities(&self, gain: f64) -> Vec<f32> {
        let top = self.counts.iter().copied().max().unwrap_or(0) as f64;
        if top <= 0.0 { return vec![0.0; self.counts.len()]; }
        // Scaled against a high share of the peak, so one very full cell doesn't darken everything else.
        let scale = 1.0 / (1.0 + top * 0.25).ln();
        self.counts.iter().map(|&c| if c == 0 { 0.0 } else { ((1.0 + c as f64).ln() * scale * gain).min(1.0) as f32 }).collect()
    }
}

/// How many pixels have each value, 0…255.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ScopeHistogram {
    pub red: Vec<u32>,
    pub green: Vec<u32>,
    pub blue: Vec<u32>,
    pub luma: Vec<u32>,
}

impl Default for ScopeHistogram {
    fn default() -> Self { ScopeHistogram { red: vec![0; 256], green: vec![0; 256], blue: vec![0; 256], luma: vec![0; 256] } }
}

impl ScopeHistogram {
    fn merge(mut self, other: ScopeHistogram) -> ScopeHistogram {
        for (a, b) in [(&mut self.red, other.red), (&mut self.green, other.green), (&mut self.blue, other.blue), (&mut self.luma, other.luma)] {
            for (x, y) in a.iter_mut().zip(b) { *x = x.wrapping_add(y); }
        }
        self
    }
}

/// Rec. 709 luma of an 8-bit pixel, rounded to a level 0…255, in whole numbers as in Swift.
#[inline]
pub fn luma8(r: usize, g: usize, b: usize) -> usize { (2126 * r + 7152 * g + 722 * b + 5000) / 10000 }

/// What the scopes show for one frame.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ScopeAnalysis {
    /// Luma per column: x across the frame, y the level (top 100 %, bottom 0 %).
    pub waveform: Option<ScopeGrid>,
    /// Red, green and blue each as a waveform (drawn side by side).
    pub parade: Option<[ScopeGrid; 3]>,
    /// Chroma: x is Cb (blue − luma), y is Cr (red − luma), up; the centre is grey. Rec. 709.
    pub vectorscope: Option<ScopeGrid>,
    pub histogram: Option<ScopeHistogram>,
}

/// One band of rows' counts, added together at the end.
#[derive(Clone)]
struct Partial { wave: ScopeGrid, parade: [ScopeGrid; 3], vector: ScopeGrid, histogram: ScopeHistogram }

impl Partial {
    fn merge(self, o: Partial) -> Partial {
        let [r, g, b] = self.parade;
        let [or, og, ob] = o.parade;
        Partial {
            wave: self.wave.merge(o.wave), parade: [r.merge(or), g.merge(og), b.merge(ob)],
            vector: self.vector.merge(o.vector), histogram: self.histogram.merge(o.histogram),
        }
    }
}

impl ScopeAnalysis {
    /// Analyses a (small) frame. `levels`: rows of the waveforms; `vector_size`: sides of the vectorscope.
    pub fn analyse(pixels: &FramePixels, kinds: &[ScopeKind], levels: usize, vector_size: usize) -> ScopeAnalysis {
        let w = pixels.width;
        let top = levels.max(2) - 1;
        let side = vector_size.max(8);
        let wants = |k| kinds.contains(&k);
        let (want_wave, want_parade) = (wants(ScopeKind::Waveform), wants(ScopeKind::Parade));
        let (want_vector, want_histogram) = (wants(ScopeKind::Vectorscope), wants(ScopeKind::Histogram));
        let grid = |on: bool, w: usize, h: usize| if on { ScopeGrid::new(w, h) } else { ScopeGrid::new(0, 0) };
        let empty = Partial {
            wave: grid(want_wave, w, top + 1),
            parade: [grid(want_parade, w, top + 1), grid(want_parade, w, top + 1), grid(want_parade, w, top + 1)],
            vector: grid(want_vector, side, side),
            histogram: if want_histogram { ScopeHistogram::default() } else { ScopeHistogram { red: vec![], green: vec![], blue: vec![], luma: vec![] } },
        };
        // Levels per 8-bit value, worked out once.
        let level: Vec<usize> = (0..256).map(|v| top - (v * top + 127) / 255).collect();
        let half = (side - 1) as f64 / 2.0;
        let rows = if pixels.is_whole() { pixels.height } else { 0 };
        // Bands of rows big enough that adding up the bands' grids costs little next to counting them.
        let band = (rows / rayon::current_num_threads().max(1)).max(16);
        let counted = (0..rows).into_par_iter().chunks(band).map(|ys| {
            let mut p = empty.clone();
            for y in ys {
                for (x, (r, g, b)) in pixels.row(y).enumerate() {
                    let l = luma8(r, g, b);
                    if want_wave { p.wave.add(x, level[l]); }
                    if want_parade {
                        p.parade[0].add(x, level[r]);
                        p.parade[1].add(x, level[g]);
                        p.parade[2].add(x, level[b]);
                    }
                    if want_vector {
                        let yf = l as f64 / 255.0;
                        // Cb, Cr in −0.5…0.5 (Rec. 709).
                        let cb = (b as f64 / 255.0 - yf) / 1.8556;
                        let cr = (r as f64 / 255.0 - yf) / 1.5748;
                        let vx = (half + cb * 2.0 * half).round() as i64;
                        let vy = (half - cr * 2.0 * half).round() as i64;
                        p.vector.add(vx.clamp(0, side as i64 - 1) as usize, vy.clamp(0, side as i64 - 1) as usize);
                    }
                    if want_histogram {
                        let h = &mut p.histogram;
                        h.red[r] = h.red[r].wrapping_add(1);
                        h.green[g] = h.green[g].wrapping_add(1);
                        h.blue[b] = h.blue[b].wrapping_add(1);
                        h.luma[l] = h.luma[l].wrapping_add(1);
                    }
                }
            }
            p
        }).reduce(|| empty.clone(), Partial::merge);
        ScopeAnalysis {
            waveform: want_wave.then_some(counted.wave),
            parade: want_parade.then_some(counted.parade),
            vectorscope: want_vector.then_some(counted.vector),
            histogram: want_histogram.then_some(counted.histogram),
        }
    }

    /// Where a colour (the usual targets: red, yellow, green, cyan, blue, magenta at 75 %) lands on a vectorscope
    /// of this side, for drawing its boxes.
    pub fn vector_target(rgb: [f64; 3], side: usize) -> (f64, f64) {
        let y = analysis::luma(rgb);
        let half = (side as f64 - 1.0) / 2.0;
        let cb = (rgb[2] - y) / 1.8556;
        let cr = (rgb[0] - y) / 1.5748;
        (half + cb * 2.0 * half, half - cr * 2.0 * half)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::Value;

    pub fn fixture() -> Value { serde_json::from_str(include_str!("swift_fixture.json")).unwrap() }

    /// The frames the Swift side measured (see swift_fixture.json): the same bytes made the same way.
    pub fn frame(name: &str) -> FramePixels {
        match name {
            "a" => {
                let (w, h) = (24, 12);
                let mut b = vec![];
                for y in 0..h {
                    for x in 0..w {
                        b.extend_from_slice(&[((x * 37 + y * 11) % 256) as u8, ((x * 13 + y * 29 + 50) % 256) as u8, ((x * 7 * y + 90) % 256) as u8, 255]);
                    }
                }
                FramePixels::rgba(w, h, b)
            }
            "b" => {
                let (w, h, bpr) = (10, 6, 48);
                let mut b = vec![7u8; bpr * h];
                for y in 0..h {
                    for x in 0..w {
                        let i = y * bpr + x * 4;
                        b[i] = ((x * 25) % 256) as u8;
                        b[i + 1] = ((y * 40 + x) % 256) as u8;
                        b[i + 2] = ((255 - x * 20) % 256) as u8;
                        b[i + 3] = 255;
                    }
                }
                FramePixels { width: w, height: h, bytes_per_row: bpr, layout: Layout::Bgra, bytes: b }
            }
            _ => {
                let (w, h) = (32, 16);
                let mut b = vec![];
                for y in 0..h {
                    for x in 0..w {
                        let v = (x + y * w) as f64 / (w * h) as f64;
                        let (mut r, mut g, mut bb) = (20.0 + v * 190.0, 15.0 + v * 160.0, 10.0 + v * 120.0);
                        if x == 31 && y > 12 { (r, g, bb) = (255.0, 255.0, 255.0); }
                        // Swift's UInt8(Double) truncates, as `as u8` does.
                        b.extend_from_slice(&[r.min(255.0) as u8, g.min(255.0) as u8, bb.min(255.0) as u8, 255]);
                    }
                }
                FramePixels::rgba(w, h, b)
            }
        }
    }

    fn non_zero(g: &ScopeGrid) -> Vec<(u64, u64)> {
        g.counts.iter().enumerate().filter(|(_, &c)| c > 0).map(|(i, &c)| (i as u64, c as u64)).collect()
    }
    fn pairs(v: &Value) -> Vec<(u64, u64)> {
        v.as_array().unwrap().iter().map(|p| (p[0].as_u64().unwrap(), p[1].as_u64().unwrap())).collect()
    }
    pub fn close(a: f64, b: &Value, e: f64) -> bool { (a - b.as_f64().unwrap()).abs() <= e }

    #[test]
    fn scopes_match_swift() {
        let f = fixture();
        for name in ["a", "b", "c"] {
            let want = &f[name];
            let (levels, side) = (want["levels"].as_u64().unwrap() as usize, want["side"].as_u64().unwrap() as usize);
            let s = ScopeAnalysis::analyse(&frame(name), &ScopeKind::ALL, levels, side);
            let wave = s.waveform.as_ref().unwrap();
            assert_eq!(non_zero(wave), pairs(&want["waveform"]), "waveform of {name}");
            for (i, g) in s.parade.as_ref().unwrap().iter().enumerate() {
                assert_eq!(non_zero(g), pairs(&want["parade"][i]), "parade {i} of {name}");
            }
            assert_eq!(non_zero(s.vectorscope.as_ref().unwrap()), pairs(&want["vector"]), "vectorscope of {name}");
            let h = s.histogram.as_ref().unwrap();
            for (i, list) in [&h.red, &h.green, &h.blue, &h.luma].iter().enumerate() {
                let w: Vec<u32> = want["hist"][i].as_array().unwrap().iter().map(|v| v.as_u64().unwrap() as u32).collect();
                assert_eq!(**list, w, "histogram {i} of {name}");
            }
            let i = wave.intensities(1.3);
            assert!(close(i.iter().map(|&v| v as f64).sum(), &want["intensitySum"], 1e-3), "intensities of {name}");
            assert!(close(i.iter().copied().fold(0.0, f32::max) as f64, &want["intensityMax"], 1e-6));
        }
        for (i, rgb) in [[1.0, 0.0, 0.0], [1.0, 1.0, 0.0], [0.0, 1.0, 0.0], [0.0, 1.0, 1.0], [0.0, 0.0, 1.0], [1.0, 0.0, 1.0]].iter().enumerate() {
            let (x, y) = ScopeAnalysis::vector_target(rgb.map(|v| v * 0.75), 128);
            assert!(close(x, &f["targets"][i][0], 1e-9) && close(y, &f["targets"][i][1], 1e-9));
        }
    }

    #[test]
    fn only_the_asked_scopes_and_broken_frames() {
        let s = ScopeAnalysis::analyse(&frame("a"), &[ScopeKind::Histogram], 128, 128);
        assert!(s.waveform.is_none() && s.parade.is_none() && s.vectorscope.is_none());
        assert_eq!(s.histogram.unwrap().luma.iter().sum::<u32>(), 24 * 12);
        // Too few bytes: nothing is counted.
        let short = FramePixels { bytes: vec![0; 10], ..frame("a") };
        assert_eq!(ScopeAnalysis::analyse(&short, &ScopeKind::ALL, 64, 64).waveform.unwrap().counts.iter().sum::<u32>(), 0);
        assert_eq!(ScopeGrid::new(3, 3).intensities(1.0), vec![0.0; 9]);
    }

    #[test]
    fn shrinking_averages_and_keeps_the_shape() {
        // 4×2 of two colours, left half and right half, shrunk to 2×1.
        let mut b = vec![];
        for _ in 0..2 { for x in 0..4 { b.extend_from_slice(if x < 2 { &[10, 20, 30, 255] } else { &[200, 100, 0, 255] }); } }
        let s = FramePixels::shrink(4, 2, &b, 2);
        assert_eq!((s.width, s.height), (2, 1));
        assert_eq!(s.bytes, vec![10, 20, 30, 255, 200, 100, 0, 255]);
        let same = FramePixels::shrink(4, 2, &b, 100);
        assert_eq!(same.bytes, b);
        assert_eq!(FramePixels::shrink(4, 2, &b[..5], 2).width, 0);
        // A 4K frame is quick: shrunk and measured well inside a frame's time even in a debug build.
        let (w, h) = (3840, 2160);
        let big: Vec<u8> = (0..w * h * 4).map(|i| (i * 7 % 251) as u8).collect();
        let start = std::time::Instant::now();
        let small = FramePixels::shrink(w, h, &big, SCOPE_WIDTH);
        let s = ScopeAnalysis::analyse(&small, &ScopeKind::ALL, 128, 128);
        assert_eq!((small.width, small.height), (320, 180));
        assert_eq!(s.waveform.unwrap().counts.iter().sum::<u32>(), 320 * 180);
        assert!(start.elapsed().as_secs_f64() < 2.0, "{:?}", start.elapsed());
    }
}
