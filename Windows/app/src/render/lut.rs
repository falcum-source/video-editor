//! Colour look-up tables: Adobe / Resolve `.cube` files (CubeLUT.swift), the built-in looks and colour matches
//! baked into tables as the iPad bakes them, and the library that finds and keeps them while an export runs.

use super::color;
use super::look::{ColorMatch, LutRef};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LutKind { OneD, ThreeD }

/// A table: 3D maps every colour to a new one (trilinear between entries); 1D maps each channel on its own.
#[derive(Clone, Debug, PartialEq)]
pub struct CubeLut {
    pub kind: LutKind,
    pub size: usize,
    pub domain_min: [f32; 3],
    pub domain_max: [f32; 3],
    /// RGB triples. 3D: red changes fastest, then green, then blue (the file's order).
    pub values: Vec<f32>,
}

/// The largest sizes read, as on the iPad.
const MAX_3D: usize = 65;
const MAX_1D: usize = 65_536;

impl CubeLut {
    /// A 3D table made by running a colour function over an even grid of 0…1 colours.
    pub fn generate(size: usize, f: impl Fn([f64; 3]) -> [f64; 3]) -> CubeLut {
        let n = size.max(2);
        let step = 1.0 / (n - 1) as f64;
        let mut values = Vec::with_capacity(n * n * n * 3);
        for b in 0..n {
            for g in 0..n {
                for r in 0..n {
                    let out = f([r as f64 * step, g as f64 * step, b as f64 * step]);
                    values.extend(out.iter().map(|&v| v as f32));
                }
            }
        }
        CubeLut { kind: LutKind::ThreeD, size: n, domain_min: [0.0; 3], domain_max: [1.0; 3], values }
    }

    /// The table's colour for an input colour. Inputs outside the domain take the nearest edge.
    #[inline]
    pub fn apply(&self, rgb: [f32; 3]) -> [f32; 3] {
        let last = (self.size - 1) as f32;
        let mut p = [0f32; 3];
        for c in 0..3 {
            let span = self.domain_max[c] - self.domain_min[c];
            let v = ((rgb[c] - self.domain_min[c]) / span).clamp(0.0, 1.0);
            p[c] = if v.is_nan() { 0.0 } else { v * last };
        }
        let v = &self.values;
        match self.kind {
            LutKind::OneD => {
                let mut out = [0f32; 3];
                for c in 0..3 {
                    let i0 = (p[c] as usize).min(self.size - 2);
                    let f = p[c] - i0 as f32;
                    let (a, b) = (v[i0 * 3 + c], v[(i0 + 1) * 3 + c]);
                    out[c] = a + (b - a) * f;
                }
                out
            }
            LutKind::ThreeD => {
                let n = self.size;
                let (r0, g0, b0) = ((p[0] as usize).min(n - 2), (p[1] as usize).min(n - 2), (p[2] as usize).min(n - 2));
                let (fr, fg, fb) = (p[0] - r0 as f32, p[1] - g0 as f32, p[2] - b0 as f32);
                let at = |r: usize, g: usize, b: usize| {
                    let i = ((b * n + g) * n + r) * 3;
                    [v[i], v[i + 1], v[i + 2]]
                };
                let mix = |a: [f32; 3], b: [f32; 3], t: f32| [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t];
                let c00 = mix(at(r0, g0, b0), at(r0 + 1, g0, b0), fr);
                let c10 = mix(at(r0, g0 + 1, b0), at(r0 + 1, g0 + 1, b0), fr);
                let c01 = mix(at(r0, g0, b0 + 1), at(r0 + 1, g0, b0 + 1), fr);
                let c11 = mix(at(r0, g0 + 1, b0 + 1), at(r0 + 1, g0 + 1, b0 + 1), fr);
                mix(mix(c00, c10, fg), mix(c01, c11, fg), fb)
            }
        }
    }

    /// Reads `.cube` text: `TITLE`, `LUT_1D_SIZE` or `LUT_3D_SIZE`, `DOMAIN_MIN` / `DOMAIN_MAX` (or Resolve's
    /// `LUT_1D_INPUT_RANGE` / `LUT_3D_INPUT_RANGE`), `#` comments, then one `r g b` line per entry. Other keywords
    /// are skipped. The error says what is wrong, in words.
    pub fn parse(text: &str) -> Result<CubeLut, String> {
        let mut size: Option<(LutKind, usize)> = None;
        let (mut domain_min, mut domain_max) = ([0f32; 3], [1f32; 3]);
        let mut values: Vec<f32> = vec![];
        let mut expected = 0usize;
        let mut data_started = false;
        for (n, raw) in text.lines().enumerate() {
            let line_no = n + 1;
            let line = raw.trim_start_matches('\u{feff}').trim();
            if line.starts_with("TITLE") {
                if data_started { return Err(format!("Line {line_no}: TITLE comes after the table's numbers.")); }
                continue;
            }
            let line = line.split('#').next().unwrap_or("");
            let parts: Vec<&str> = line.split_whitespace().collect();
            let Some(first) = parts.first() else { continue };
            if first.starts_with(|c: char| c.is_alphabetic()) {
                if data_started { return Err(format!("Line {line_no}: {first} comes after the table's numbers.")); }
                let numbers = |count: usize| -> Result<Vec<f32>, String> {
                    if parts.len() != count + 1 { return Err(format!("Line {line_no}: {first} needs {count} numbers.")); }
                    parts[1..].iter().map(|s| s.parse::<f32>().ok().filter(|v| v.is_finite())
                        .ok_or_else(|| format!("Line {line_no}: \"{s}\" after {first} isn't a number."))).collect()
                };
                match *first {
                    "LUT_1D_SIZE" | "LUT_3D_SIZE" => {
                        let three = *first == "LUT_3D_SIZE";
                        let n: usize = parts.get(1).filter(|_| parts.len() == 2).and_then(|s| s.parse().ok())
                            .ok_or_else(|| format!("Line {line_no}: {first} needs one whole number."))?;
                        if size.is_some() { return Err(format!("Line {line_no}: The table's size is given twice.")); }
                        let limit = if three { MAX_3D } else { MAX_1D };
                        if !(2..=limit).contains(&n) {
                            return Err(format!("Line {line_no}: {first} {n} isn't supported (2 to {limit})."));
                        }
                        expected = if three { n * n * n } else { n };
                        size = Some((if three { LutKind::ThreeD } else { LutKind::OneD }, n));
                        values.reserve(expected * 3);
                    }
                    "DOMAIN_MIN" => { let v = numbers(3)?; domain_min = [v[0], v[1], v[2]]; }
                    "DOMAIN_MAX" => { let v = numbers(3)?; domain_max = [v[0], v[1], v[2]]; }
                    "LUT_1D_INPUT_RANGE" | "LUT_3D_INPUT_RANGE" => {
                        let v = numbers(2)?;
                        domain_min = [v[0]; 3];
                        domain_max = [v[1]; 3];
                    }
                    _ => {}
                }
                continue;
            }
            if expected == 0 { return Err(format!("Line {line_no}: Numbers come before LUT_3D_SIZE or LUT_1D_SIZE.")); }
            data_started = true;
            if parts.len() != 3 { return Err(format!("Line {line_no}: Each line of the table needs 3 numbers (red, green, blue).")); }
            if values.len() >= expected * 3 {
                return Err(format!("Line {line_no}: The table has more than the {expected} lines its size says."));
            }
            for s in parts {
                values.push(s.parse::<f32>().ok().filter(|v| v.is_finite())
                    .ok_or_else(|| format!("Line {line_no}: \"{s}\" isn't a number."))?);
            }
        }
        let Some((kind, size)) = size else {
            return Err("This isn't a .cube file: it has no LUT_3D_SIZE or LUT_1D_SIZE.".into());
        };
        if values.len() != expected * 3 {
            return Err(format!("The table has {} lines; its size needs {expected}.", values.len() / 3));
        }
        if (0..3).any(|c| domain_min[c] >= domain_max[c]) {
            return Err("DOMAIN_MIN must be below DOMAIN_MAX in every channel.".into());
        }
        Ok(CubeLut { kind, size, domain_min, domain_max, values })
    }
}

/// Finds the tables a project's clips use and keeps them for the export: built-in looks (made in code), `.cube`
/// files imported into the project (`<project>/LUTs/<id>.cube`, as on the iPad) and colour matches. Safe to share
/// between threads.
pub struct LutLibrary {
    folder: Option<PathBuf>,
    tables: Mutex<HashMap<String, Option<Arc<CubeLut>>>>,
}

impl LutLibrary {
    /// `folder`: the project's `LUTs` folder; None when there is none (only built-in looks then).
    pub fn new(folder: Option<PathBuf>) -> LutLibrary { LutLibrary { folder, tables: Mutex::new(HashMap::new()) } }

    /// For a project whose media are in `media_folder` (`<project>/Media`): its `<project>/LUTs`.
    pub fn for_media_folder(media_folder: &std::path::Path) -> LutLibrary {
        LutLibrary::new(media_folder.parent().map(|p| p.join("LUTs")))
    }

    fn cached(&self, key: &str, make: impl FnOnce() -> Option<CubeLut>) -> Option<Arc<CubeLut>> {
        if let Some(found) = self.tables.lock().get(key) { return found.clone(); }
        let made = make().map(Arc::new);
        let mut tables = self.tables.lock();
        // A slider dragged in the preview makes many matches: only so many are kept.
        if tables.len() > 64 { tables.clear(); }
        tables.insert(key.to_string(), made.clone());
        made
    }

    /// A look's table; None when an imported file is missing or doesn't read (the look is then left out, as on
    /// the iPad).
    pub fn table(&self, look: &LutRef) -> Option<Arc<CubeLut>> {
        self.cached(&look.id, || {
            if let Some(name) = look.id.strip_prefix("builtin.") {
                let look = color::BuiltInLook::read(name)?;
                return Some(CubeLut::generate(color::BuiltInLook::CUBE_SIZE, |c| look.transform(c)));
            }
            let folder = self.folder.as_ref()?;
            // The iPad names files by the id in capitals; a hand-copied file might not be.
            let text = [look.id.clone(), look.id.to_uppercase(), look.id.to_lowercase()].iter()
                .find_map(|id| std::fs::read(folder.join(format!("{id}.cube"))).ok())?;
            CubeLut::parse(&String::from_utf8_lossy(&text)).ok()
        })
    }

    /// A colour match baked into a 33³ table, as the iPad draws it.
    pub fn match_table(&self, m: &ColorMatch) -> Arc<CubeLut> {
        self.cached(&m.cache_key(), || Some(CubeLut::generate(33, |c| color::apply_match(m, c))))
            .expect("a match always makes a table")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: [f32; 3], b: [f32; 3], e: f32) -> bool { (0..3).all(|i| (a[i] - b[i]).abs() <= e) }

    #[test]
    fn an_identity_table_changes_nothing() {
        let id = CubeLut::generate(17, |c| c);
        for c in [[0.0, 0.0, 0.0], [1.0, 1.0, 1.0], [0.3, 0.6, 0.9], [0.123, 0.5, 0.77]] {
            assert!(close(id.apply(c), c, 1e-6));
        }
        // Outside the domain: the nearest edge.
        assert!(close(id.apply([-1.0, 2.0, 0.5]), [0.0, 1.0, 0.5], 1e-6));
    }

    #[test]
    fn parsing_cube_text() {
        let text = "\u{feff}TITLE \"Swap # red\"\n# a comment\nLUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n\
                    0 0 0\n0 0 1\n0 1 0\n0 1 1\n1 0 0\n1 0 1\n1 1 0\n1 1 1\n";
        let lut = CubeLut::parse(text).unwrap();
        assert_eq!((lut.kind, lut.size), (LutKind::ThreeD, 2));
        // This table swaps red and blue.
        assert!(close(lut.apply([1.0, 0.0, 0.0]), [0.0, 0.0, 1.0], 1e-6));
        assert!(close(lut.apply([0.2, 0.5, 0.8]), [0.8, 0.5, 0.2], 1e-6));
        let one = CubeLut::parse("LUT_1D_SIZE 3\nLUT_1D_INPUT_RANGE 0 2\n0 0 0\n0.5 1 0.25\n1 1 1\n").unwrap();
        assert_eq!(one.kind, LutKind::OneD);
        assert!(close(one.apply([1.0, 1.0, 2.0]), [0.5, 1.0, 1.0], 1e-6));
        assert!(close(one.apply([0.5, 0.5, 0.5]), [0.25, 0.5, 0.125], 1e-6));
    }

    #[test]
    fn bad_cube_files_say_why() {
        assert!(CubeLut::parse("0 0 0\n").unwrap_err().contains("before LUT_3D_SIZE"));
        assert!(CubeLut::parse("hello").unwrap_err().contains("isn't a .cube"));
        assert!(CubeLut::parse("LUT_3D_SIZE 99\n").unwrap_err().contains("isn't supported"));
        assert!(CubeLut::parse("LUT_3D_SIZE 2\n0 0 0\n").unwrap_err().contains("needs 8"));
        assert!(CubeLut::parse("LUT_1D_SIZE 2\n0 0\n").unwrap_err().contains("3 numbers"));
        assert!(CubeLut::parse("LUT_1D_SIZE 2\nDOMAIN_MIN 1 1 1\n0 0 0\n1 1 1\n").unwrap_err().contains("DOMAIN_MIN"));
    }

    #[test]
    fn the_library_finds_builtin_and_imported_looks() {
        let dir = std::env::temp_dir().join(format!("luts-{}-{}", std::process::id(), line!()));
        std::fs::create_dir_all(&dir).unwrap();
        let id = "0A1B2C3D-0000-4000-8000-000000000001";
        std::fs::write(dir.join(format!("{id}.cube")), "LUT_1D_SIZE 2\n1 1 1\n0 0 0\n").unwrap();
        let lib = LutLibrary::new(Some(dir.clone()));
        let r = |id: &str| LutRef { id: id.into(), intensity: 1.0, intensity_keys: vec![] };
        let inverted = lib.table(&r(id)).unwrap();
        assert!(close(inverted.apply([0.25, 0.5, 1.0]), [0.75, 0.5, 0.0], 1e-6));
        assert!(lib.table(&r(&id.to_lowercase())).is_some());
        assert!(lib.table(&r("0A1B2C3D-0000-4000-8000-000000000009")).is_none());
        let bw = lib.table(&r("builtin.blackAndWhite")).unwrap();
        let grey = bw.apply([1.0, 0.0, 0.0]);
        assert!((grey[0] - grey[1]).abs() < 1e-6 && (grey[1] - grey[2]).abs() < 1e-6);
        assert!(lib.table(&r("builtin.nothing")).is_none());
        assert!(LutLibrary::new(None).table(&r(id)).is_none());
        std::fs::remove_dir_all(dir).ok();
    }
}
