//! Animated GIF writing, for File → Export GIF… (the iPad writes them with ImageIO; Windows has no animated-GIF
//! encoder of its own that sets frame delays, so this is a small one): one fixed palette for every frame (the
//! levels per channel of `AnimatedColorQuality`), Floyd–Steinberg dithering when asked, LZW compression, and the
//! NETSCAPE2.0 block for looping. Every frame is whole (no transparency tricks): simple, and what players expect.

use std::io::Write;

/// A fixed palette: `levels` red × green × blue steps (at most 256 colours).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Palette {
    pub levels: [u32; 3],
}

impl Palette {
    /// From a quality's levels per channel (None: the most a GIF holds, 8 × 8 × 4).
    pub fn for_levels(levels: Option<u32>) -> Palette {
        match levels {
            Some(n) => { let n = n.clamp(2, 6); Palette { levels: [n, n, n] } }
            None => Palette { levels: [8, 8, 4] },
        }
    }

    pub fn len(&self) -> usize { (self.levels[0] * self.levels[1] * self.levels[2]) as usize }

    /// The colours, red slowest.
    pub fn colours(&self) -> Vec<[u8; 3]> {
        let step = |l: u32, i: u32| ((i as f32 * 255.0 / (l - 1) as f32).round()) as u8;
        let [lr, lg, lb] = self.levels;
        let mut out = Vec::with_capacity(self.len());
        for r in 0..lr { for g in 0..lg { for b in 0..lb { out.push([step(lr, r), step(lg, g), step(lb, b)]); } } }
        out
    }

    /// The nearest colour's index and the colour itself.
    fn nearest(&self, c: [f32; 3]) -> (u8, [f32; 3]) {
        let [lr, lg, lb] = self.levels;
        let q = |v: f32, l: u32| ((v.clamp(0.0, 255.0) * (l - 1) as f32 / 255.0).round()) as u32;
        let (r, g, b) = (q(c[0], lr), q(c[1], lg), q(c[2], lb));
        let back = |i: u32, l: u32| i as f32 * 255.0 / (l - 1) as f32;
        (((r * lg + g) * lb + b) as u8, [back(r, lr), back(g, lg), back(b, lb)])
    }

    /// An RGBA picture (alpha ignored) as palette indices, with its error spread over the neighbours when
    /// `dither` (Floyd–Steinberg).
    pub fn index(&self, rgba: &[u8], width: usize, height: usize, dither: bool) -> Vec<u8> {
        let mut out = vec![0u8; width * height];
        if !dither {
            for (o, px) in out.iter_mut().zip(rgba.chunks_exact(4)) {
                *o = self.nearest([px[0] as f32, px[1] as f32, px[2] as f32]).0;
            }
            return out;
        }
        // Two rows of carried error: this one and the next.
        let mut here = vec![[0f32; 3]; width + 2];
        let mut next = vec![[0f32; 3]; width + 2];
        for y in 0..height {
            for x in 0..width {
                let i = (y * width + x) * 4;
                let want: [f32; 3] = std::array::from_fn(|k| rgba[i + k] as f32 + here[x + 1][k]);
                let (index, got) = self.nearest(want);
                out[y * width + x] = index;
                let err: [f32; 3] = std::array::from_fn(|k| want[k].clamp(0.0, 255.0) - got[k]);
                for k in 0..3 {
                    here[x + 2][k] += err[k] * 7.0 / 16.0;
                    next[x][k] += err[k] * 3.0 / 16.0;
                    next[x + 1][k] += err[k] * 5.0 / 16.0;
                    next[x + 2][k] += err[k] / 16.0;
                }
            }
            std::mem::swap(&mut here, &mut next);
            next.iter_mut().for_each(|e| *e = [0.0; 3]);
        }
        out
    }
}

/// Writes an animated GIF frame by frame.
pub struct GifWriter<W: Write> {
    out: W,
    width: u16,
    height: u16,
    pub palette: Palette,
    dither: bool,
}

impl<W: Write> GifWriter<W> {
    /// The header, the palette and, for an animation, how often it plays (`loop_count` 0: for ever).
    pub fn new(mut out: W, width: u16, height: u16, palette: Palette, dither: bool, loop_count: u16) -> std::io::Result<Self> {
        out.write_all(b"GIF89a")?;
        out.write_all(&width.to_le_bytes())?;
        out.write_all(&height.to_le_bytes())?;
        // A global colour table of 256 entries (2^(7+1)), 8 bits of colour resolution.
        out.write_all(&[0xF7, 0, 0])?;
        let mut table = palette.colours();
        table.resize(256, [0, 0, 0]);
        for c in table { out.write_all(&c)?; }
        out.write_all(&[0x21, 0xFF, 0x0B])?;
        out.write_all(b"NETSCAPE2.0")?;
        out.write_all(&[0x03, 0x01])?;
        out.write_all(&loop_count.to_le_bytes())?;
        out.write_all(&[0x00])?;
        Ok(GifWriter { out, width, height, palette, dither })
    }

    /// One frame (RGBA, the writer's size), shown for `delay` seconds (to the hundredth).
    pub fn frame(&mut self, rgba: &[u8], delay: f64) -> std::io::Result<()> {
        let (w, h) = (self.width as usize, self.height as usize);
        let indices = self.palette.index(rgba, w, h, self.dither);
        let centis = (delay * 100.0).round().clamp(1.0, 65_535.0) as u16;
        // Graphic control: "leave in place" disposal, the delay, no transparent colour.
        self.out.write_all(&[0x21, 0xF9, 0x04, 0x04])?;
        self.out.write_all(&centis.to_le_bytes())?;
        self.out.write_all(&[0x00, 0x00])?;
        self.out.write_all(&[0x2C, 0, 0, 0, 0])?;
        self.out.write_all(&self.width.to_le_bytes())?;
        self.out.write_all(&self.height.to_le_bytes())?;
        self.out.write_all(&[0x00, 8])?;
        let data = lzw(&indices, 8);
        for block in data.chunks(255) {
            self.out.write_all(&[block.len() as u8])?;
            self.out.write_all(block)?;
        }
        self.out.write_all(&[0x00])
    }

    /// The trailer. Gives the output back.
    pub fn finish(mut self) -> std::io::Result<W> {
        self.out.write_all(&[0x3B])?;
        self.out.flush()?;
        Ok(self.out)
    }
}

/// GIF's LZW: variable-width codes (from `min_size + 1` bits up to 12), least significant bit first, a clear code
/// first and whenever the table is full, an end code last.
pub fn lzw(data: &[u8], min_size: u8) -> Vec<u8> {
    let clear = 1u16 << min_size;
    let end = clear + 1;
    let mut out = Vec::with_capacity(data.len() / 2 + 16);
    let (mut acc, mut bits) = (0u32, 0u32);
    let mut emit = |code: u16, size: u32, out: &mut Vec<u8>| {
        acc |= (code as u32) << bits;
        bits += size;
        while bits >= 8 { out.push(acc as u8); acc >>= 8; bits -= 8; }
    };
    let mut table: std::collections::HashMap<(u16, u8), u16> = std::collections::HashMap::new();
    let mut size = min_size as u32 + 1;
    let mut next = end + 1;
    emit(clear, size, &mut out);
    let mut current: Option<u16> = None;
    for &b in data {
        let Some(prefix) = current else { current = Some(b as u16); continue };
        if let Some(&code) = table.get(&(prefix, b)) { current = Some(code); continue; }
        emit(prefix, size, &mut out);
        if next < 4096 {
            table.insert((prefix, b), next);
            // The decoder widens its codes one step later than the encoder adds the entry.
            if next == (1 << size) && size < 12 { size += 1; }
            next += 1;
        } else {
            emit(clear, size, &mut out);
            table.clear();
            size = min_size as u32 + 1;
            next = end + 1;
        }
        current = Some(b as u16);
    }
    if let Some(c) = current { emit(c, size, &mut out); }
    emit(end, size, &mut out);
    if bits > 0 { out.push(acc as u8); }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A plain GIF LZW decoder, to check the encoder against.
    fn unlzw(data: &[u8], min_size: u8) -> Vec<u8> {
        let clear = 1u16 << min_size;
        let end = clear + 1;
        let (mut pos, mut size) = (0usize, min_size as usize + 1);
        let read = |pos: &mut usize, size: usize| -> u16 {
            let mut v = 0u32;
            for i in 0..size {
                let bit = (data[(*pos + i) / 8] >> ((*pos + i) % 8)) & 1;
                v |= (bit as u32) << i;
            }
            *pos += size;
            v as u16
        };
        let mut dict: Vec<Vec<u8>> = vec![];
        let reset = |dict: &mut Vec<Vec<u8>>| { *dict = (0..clear).map(|i| vec![i as u8]).collect(); dict.push(vec![]); dict.push(vec![]); };
        reset(&mut dict);
        let mut out = vec![];
        let mut prev: Option<Vec<u8>> = None;
        loop {
            let code = read(&mut pos, size);
            if code == clear { reset(&mut dict); size = min_size as usize + 1; prev = None; continue; }
            if code == end { break; }
            let entry = if (code as usize) < dict.len() {
                dict[code as usize].clone()
            } else {
                let p = prev.clone().unwrap();
                let mut e = p.clone();
                e.push(p[0]);
                e
            };
            out.extend_from_slice(&entry);
            if let Some(p) = prev {
                let mut n = p.clone();
                n.push(entry[0]);
                dict.push(n);
                if dict.len() == (1 << size) && size < 12 { size += 1; }
            }
            prev = Some(entry);
        }
        out
    }

    #[test]
    fn lzw_round_trips_long_and_varied_data() {
        let mut x = 7u32;
        let noise: Vec<u8> = (0..20_000).map(|_| { x = x.wrapping_mul(1_103_515_245).wrapping_add(12_345); (x >> 16) as u8 }).collect();
        let runs: Vec<u8> = (0..30_000).map(|i| ((i / 37) % 5) as u8).collect();
        for data in [noise, runs, vec![], vec![3], vec![0; 9000]] {
            assert_eq!(unlzw(&lzw(&data, 8), 8), data);
        }
    }

    #[test]
    fn palettes_and_dithering() {
        let p = Palette::for_levels(Some(6));
        assert_eq!(p.len(), 216);
        assert_eq!(p.colours()[0], [0, 0, 0]);
        assert_eq!(p.colours()[215], [255, 255, 255]);
        assert_eq!(Palette::for_levels(None).len(), 256);
        // A grey between two levels: plain gives one colour, dithering mixes both, close to the grey on average.
        let grey = vec![[120u8, 120, 120, 255]; 64].concat();
        let plain = p.index(&grey, 8, 8, false);
        assert!(plain.iter().all(|&i| i == plain[0]));
        let mixed = p.index(&grey, 8, 8, true);
        let colours = p.colours();
        let mean = mixed.iter().map(|&i| colours[i as usize][0] as f32).sum::<f32>() / 64.0;
        assert!((mean - 120.0).abs() < 6.0, "{mean}");
        assert!(mixed.iter().any(|&i| i != mixed[0]));
    }

    #[test]
    fn a_gif_file_has_its_parts() {
        let w = GifWriter::new(Vec::new(), 2, 2, Palette::for_levels(Some(4)), false, 0).unwrap();
        let mut w = w;
        w.frame(&[255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255], 0.25).unwrap();
        w.frame(&[0; 16], 0.1).unwrap();
        let bytes = w.finish().unwrap();
        assert_eq!(&bytes[..6], b"GIF89a");
        assert_eq!(&bytes[6..10], &[2, 0, 2, 0]);
        assert_eq!(*bytes.last().unwrap(), 0x3B);
        let text = String::from_utf8_lossy(&bytes);
        assert!(text.contains("NETSCAPE2.0"));
        // Two graphic control blocks with 25 and 10 hundredths.
        let gce: Vec<usize> = bytes.windows(3).enumerate().filter(|(_, w)| w == &[0x21, 0xF9, 0x04]).map(|(i, _)| i).collect();
        assert_eq!(gce.len(), 2);
        assert_eq!(u16::from_le_bytes([bytes[gce[0] + 4], bytes[gce[0] + 5]]), 25);
        assert_eq!(u16::from_le_bytes([bytes[gce[1] + 4], bytes[gce[1] + 5]]), 10);
    }
}
