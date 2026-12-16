//! The frames file of a matte asset (`frames-r<revision>.dmat`): every matte frame of one subject, with the
//! source time it belongs to. Simple enough to read in a few dozen lines on any platform (docs/matte-asset.md).
//!
//! All numbers little-endian.
//!
//! ```text
//! header, 24 bytes:  "DMAT"  u16 version (1)  u16 bits per sample (8 or 16)  u32 width  u32 height
//!                    u32 frame count  u32 reserved (0)
//! frame table, 40 bytes a frame, sorted by time, no two at the same time:
//!                    i64 time (source flicks)  i64 duration (flicks)  u64 offset (from the file's start)
//!                    u32 length  u32 CRC-32 of the payload  u8 flags  u8 confidence (0…255)  u16 reserved
//!                    u32 reserved
//! payloads:          each frame's samples, row by row from the top, PackBits-compressed (16-bit samples as two
//!                    bytes, low byte first). An empty payload (length 0) is a frame with no subject: all 0.
//! ```

use crate::crc32;
use crate::matte::{Matte, Precision};
use editor_core::Time;

pub const MAGIC: &[u8; 4] = b"DMAT";
pub const VERSION: u16 = 1;
const HEADER: usize = 24;
const ENTRY: usize = 40;

/// What is known about one frame's matte.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct FrameFlags(pub u8);

impl FrameFlags {
    /// The backend wasn't sure (low confidence, a likely occlusion or a subject re-entering): worth checking.
    pub const UNCERTAIN: u8 = 1;
    /// The subject wasn't found in this frame (the matte is empty).
    pub const LOST: u8 = 2;
    /// The user corrected this frame by hand; propagation starts from such frames.
    pub const CORRECTED: u8 = 4;
    /// The first frame after a scene change: propagation stopped or restarted here.
    pub const SCENE_CUT: u8 = 8;

    pub fn has(self, flag: u8) -> bool { self.0 & flag != 0 }
    pub fn with(self, flag: u8) -> FrameFlags { FrameFlags(self.0 | flag) }
}

/// One frame's place in the file, without its samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameEntry {
    /// The source frame's presentation time, in the media's own time (flicks), as the decoder gives it.
    pub time: Time,
    pub duration: Time,
    pub flags: FrameFlags,
    pub confidence: u8,
}

/// A frame ready to be written: its entry and its compressed samples.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EncodedFrame {
    pub entry: FrameEntry,
    pub payload: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum DmatError {
    NotDmat,
    NewerVersion(u16),
    Damaged(String),
}

impl std::fmt::Display for DmatError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DmatError::NotDmat => write!(f, "not a matte file"),
            DmatError::NewerVersion(v) => write!(f, "made by a newer version (matte format {v})"),
            DmatError::Damaged(why) => write!(f, "damaged matte file: {why}"),
        }
    }
}

/// Compresses one matte frame. A matte of the wrong precision is an error of the caller.
pub fn encode_frame(matte: &Matte, entry: FrameEntry) -> EncodedFrame {
    let payload = if matte.values.iter().all(|&v| v == 0) {
        Vec::new()
    } else {
        let raw: Vec<u8> = match matte.precision {
            Precision::Bits8 => matte.values.iter().map(|&v| (v / 257) as u8).collect(),
            Precision::Bits16 => matte.values.iter().flat_map(|v| v.to_le_bytes()).collect(),
        };
        packbits(&raw)
    };
    EncodedFrame { entry, payload }
}

/// The whole file. Frames must be sorted by time with no two at the same time, and every matte the given size.
pub fn write(width: u32, height: u32, precision: Precision, frames: &[EncodedFrame]) -> Result<Vec<u8>, DmatError> {
    for pair in frames.windows(2) {
        if pair[1].entry.time <= pair[0].entry.time {
            return Err(DmatError::Damaged("frames out of order".into()));
        }
    }
    let mut out = Vec::with_capacity(HEADER + ENTRY * frames.len() + frames.iter().map(|f| f.payload.len()).sum::<usize>());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&precision.bits().to_le_bytes());
    out.extend_from_slice(&width.to_le_bytes());
    out.extend_from_slice(&height.to_le_bytes());
    out.extend_from_slice(&(frames.len() as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    let mut offset = (HEADER + ENTRY * frames.len()) as u64;
    for f in frames {
        out.extend_from_slice(&f.entry.time.0.to_le_bytes());
        out.extend_from_slice(&f.entry.duration.0.to_le_bytes());
        out.extend_from_slice(&offset.to_le_bytes());
        out.extend_from_slice(&(f.payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&crc32::checksum(&f.payload).to_le_bytes());
        out.push(f.entry.flags.0);
        out.push(f.entry.confidence);
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        offset += f.payload.len() as u64;
    }
    for f in frames { out.extend_from_slice(&f.payload); }
    Ok(out)
}

/// A frames file read into memory: its table, and each frame decoded only when asked for.
#[derive(Clone, Debug)]
pub struct DmatFile {
    pub width: u32,
    pub height: u32,
    pub precision: Precision,
    pub entries: Vec<FrameEntry>,
    spans: Vec<(usize, usize, u32)>,
    data: std::sync::Arc<Vec<u8>>,
}

impl DmatFile {
    pub fn parse(data: Vec<u8>) -> Result<DmatFile, DmatError> {
        let damaged = |why: &str| DmatError::Damaged(why.to_string());
        if data.len() < HEADER || &data[0..4] != MAGIC { return Err(DmatError::NotDmat); }
        let u16_at = |i: usize| u16::from_le_bytes([data[i], data[i + 1]]);
        let u32_at = |i: usize| u32::from_le_bytes(data[i..i + 4].try_into().unwrap());
        let u64_at = |i: usize| u64::from_le_bytes(data[i..i + 8].try_into().unwrap());
        let version = u16_at(4);
        if version > VERSION { return Err(DmatError::NewerVersion(version)); }
        let precision = Precision::from_bits(u16_at(6)).ok_or_else(|| damaged("bits per sample"))?;
        let (width, height, count) = (u32_at(8), u32_at(12), u32_at(16) as usize);
        let samples = width as u64 * height as u64;
        if width == 0 || height == 0 || samples > 16384 * 16384 { return Err(damaged("size")); }
        let table_end = count.checked_mul(ENTRY).and_then(|n| n.checked_add(HEADER)).ok_or_else(|| damaged("count"))?;
        if table_end > data.len() { return Err(damaged("frame table cut short")); }
        let mut entries = Vec::with_capacity(count);
        let mut spans = Vec::with_capacity(count);
        for i in 0..count {
            let e = HEADER + i * ENTRY;
            let time = Time(u64_at(e) as i64);
            let duration = Time(u64_at(e + 8) as i64);
            let offset = u64_at(e + 16) as usize;
            let length = u32_at(e + 24) as usize;
            let crc = u32_at(e + 28);
            if offset < table_end || offset.checked_add(length).map_or(true, |end| end > data.len()) {
                return Err(damaged("payload outside the file"));
            }
            if duration.0 <= 0 { return Err(damaged("frame without a duration")); }
            if let Some(last) = entries.last().map(|x: &FrameEntry| x.time) {
                if time <= last { return Err(damaged("frames out of order")); }
            }
            entries.push(FrameEntry { time, duration, flags: FrameFlags(data[e + 32]), confidence: data[e + 33] });
            spans.push((offset, length, crc));
        }
        Ok(DmatFile { width, height, precision, entries, spans, data: std::sync::Arc::new(data) })
    }

    /// Frame `index` as it is stored (its checksum checked), to write again unchanged.
    pub fn encoded(&self, index: usize) -> Result<EncodedFrame, DmatError> {
        let (offset, length, crc) = self.spans[index];
        let payload = &self.data[offset..offset + length];
        if crc32::checksum(payload) != crc { return Err(DmatError::Damaged(format!("frame {index} checksum"))); }
        Ok(EncodedFrame { entry: self.entries[index], payload: payload.to_vec() })
    }

    /// Frame `index`'s matte, its checksum checked.
    pub fn frame(&self, index: usize) -> Result<Matte, DmatError> {
        let (offset, length, crc) = self.spans[index];
        let payload = &self.data[offset..offset + length];
        if crc32::checksum(payload) != crc { return Err(DmatError::Damaged(format!("frame {index} checksum"))); }
        if length == 0 { return Ok(Matte::empty(self.width, self.height, self.precision)); }
        let n = self.width as usize * self.height as usize;
        let raw = unpackbits(payload, n * self.precision.bytes_per_sample())
            .ok_or_else(|| DmatError::Damaged(format!("frame {index} samples")))?;
        let values = match self.precision {
            Precision::Bits8 => raw.iter().map(|&b| b as u16 * 257).collect(),
            Precision::Bits16 => raw.chunks_exact(2).map(|p| u16::from_le_bytes([p[0], p[1]])).collect(),
        };
        Ok(Matte { width: self.width, height: self.height, precision: self.precision, values })
    }
}

/// PackBits: a header byte n, then n + 1 literal bytes (n 0…127) or one byte repeated 1 − n times (n −127…−1).
pub fn packbits(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() / 8 + 16);
    let mut i = 0;
    while i < data.len() {
        let mut run = 1;
        while i + run < data.len() && run < 128 && data[i + run] == data[i] { run += 1; }
        if run >= 2 {
            out.push((1i16 - run as i16) as i8 as u8);
            out.push(data[i]);
            i += run;
            continue;
        }
        // Literals until a run of 2 or more starts (or 128 bytes).
        let start = i;
        while i < data.len() && i - start < 128 {
            if i + 1 < data.len() && data[i + 1] == data[i] { break; }
            i += 1;
        }
        if i == start { i += 1; } // a lone byte before a run
        out.push((i - start - 1) as u8);
        out.extend_from_slice(&data[start..i]);
    }
    out
}

/// The bytes PackBits made, or nil if they don't make exactly `expected` bytes.
pub fn unpackbits(data: &[u8], expected: usize) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(expected);
    let mut i = 0;
    while i < data.len() {
        let n = data[i] as i8;
        i += 1;
        if n >= 0 {
            let count = n as usize + 1;
            if i + count > data.len() { return None; }
            out.extend_from_slice(&data[i..i + count]);
            i += count;
        } else if n != -128 {
            let b = *data.get(i)?;
            i += 1;
            out.extend(std::iter::repeat(b).take((1 - n as i16) as usize));
        }
        if out.len() > expected { return None; }
    }
    (out.len() == expected).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(time: i64) -> FrameEntry {
        FrameEntry { time: Time(time), duration: Time(23_543_520), flags: FrameFlags::default(), confidence: 255 }
    }

    #[test]
    fn packbits_round_trips() {
        let cases: Vec<Vec<u8>> = vec![
            vec![], vec![7], vec![1, 1], vec![1, 2], vec![0; 1000], (0..=255).collect(),
            [vec![0; 300], (0..200).map(|i| (i % 3) as u8).collect(), vec![255; 129], vec![4, 5, 5]].concat(),
        ];
        for c in cases {
            let packed = packbits(&c);
            assert_eq!(unpackbits(&packed, c.len()).as_deref(), Some(&c[..]), "{c:?}");
        }
        assert_eq!(unpackbits(&[0x02, 1, 2], 3), None); // cut short
        assert_eq!(unpackbits(&[0xFE, 9], 2), None); // too many
    }

    #[test]
    fn file_round_trips_at_both_precisions() {
        for precision in [Precision::Bits8, Precision::Bits16] {
            let cov: Vec<f32> = (0..12 * 7).map(|i| ((i * 37) % 100) as f32 / 99.0).collect();
            let a = Matte::from_coverage(12, 7, precision, &cov);
            let b = Matte::empty(12, 7, precision);
            let mut e = entry(23_543_520);
            e.flags = FrameFlags::default().with(FrameFlags::UNCERTAIN);
            e.confidence = 77;
            let frames = vec![encode_frame(&a, entry(0)), encode_frame(&b, e)];
            let bytes = write(12, 7, precision, &frames).unwrap();
            let file = DmatFile::parse(bytes).unwrap();
            assert_eq!(file.entries, vec![entry(0), e]);
            assert_eq!(file.frame(0).unwrap(), a);
            assert_eq!(file.frame(1).unwrap(), b);
        }
    }

    #[test]
    fn damage_is_found() {
        let m = Matte::from_gray8(2, 2, &[0, 10, 200, 255]);
        let bytes = write(2, 2, Precision::Bits8, &[encode_frame(&m, entry(0))]).unwrap();
        let mut broken = bytes.clone();
        let last = broken.len() - 1;
        broken[last] ^= 1;
        assert!(matches!(DmatFile::parse(broken).unwrap().frame(0), Err(DmatError::Damaged(_))));
        assert!(matches!(DmatFile::parse(bytes[..30].to_vec()), Err(DmatError::Damaged(_))));
        let mut newer = bytes.clone();
        newer[4] = 9;
        assert_eq!(DmatFile::parse(newer).unwrap_err(), DmatError::NewerVersion(9));
        assert_eq!(DmatFile::parse(b"PNG!".to_vec()).unwrap_err(), DmatError::NotDmat);
        let twice = [encode_frame(&m, entry(5)), encode_frame(&m, entry(5))];
        assert!(write(2, 2, Precision::Bits8, &twice).is_err());
    }
}
