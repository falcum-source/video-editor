//! Copying a drawn frame (NV12: a full-size plane of brightness, then a half-size plane of colour pairs; or P010,
//! the same with 16 bits a value) into the encoder's buffer, whose rows may be longer than the picture (`pitch`),
//! as 8-bit NV12 or 10-bit P010.

/// A frame as the driver gives it.
#[derive(Clone, Copy)]
pub(crate) enum Frame<'a> {
    Nv12(&'a [u8]),
    P010(&'a [u16]),
}

/// Copies a frame into a P010 or NV12 destination. A P010 frame only goes into a P010 destination (the writer
/// rounds it to NV12 first for an 8-bit encoder). False if a size doesn't match.
pub(crate) fn copy_frame(frame: Frame, width: usize, height: usize, ten_bit: bool, dst: &mut [u8], pitch: usize) -> bool {
    match frame {
        Frame::Nv12(nv12) => copy(nv12, width, height, ten_bit, dst, pitch),
        Frame::P010(p010) => ten_bit && copy_p010(p010, width, height, dst, pitch),
    }
}

/// P010 (rows `width` values long) into `dst` (rows `pitch` bytes apart).
fn copy_p010(p010: &[u16], width: usize, height: usize, dst: &mut [u8], pitch: usize) -> bool {
    let row = width * 2;
    if width == 0 || height == 0 || p010.len() < nv12_len(width, height) || pitch < row || dst.len() < needed(height, pitch) {
        return false;
    }
    for (y, src) in p010.chunks_exact(width).take(height + height / 2).enumerate() {
        for (o, &v) in dst[y * pitch..y * pitch + row].chunks_exact_mut(2).zip(src) {
            o.copy_from_slice(&v.to_le_bytes());
        }
    }
    true
}

/// Bytes a frame takes in NV12 with rows exactly `width` long.
pub(crate) fn nv12_len(width: usize, height: usize) -> usize { width * height + width * (height / 2) }

/// Bytes a row of the destination needs: P010 keeps each value in 16 bits.
pub(crate) fn row_bytes(width: usize, ten_bit: bool) -> usize { if ten_bit { width * 2 } else { width } }

/// Bytes the destination needs with rows `pitch` apart: both planes, the colour plane right after the brightness.
pub(crate) fn needed(height: usize, pitch: usize) -> usize { pitch * (height + height / 2) }

/// Copies `nv12` (rows `width` long) into `dst` (rows `pitch` apart). P010 holds each 8-bit value in the top bits
/// of 16 (value × 256 is the same level in 10 bits, shifted as P010 keeps them). False if a size doesn't match.
pub(crate) fn copy(nv12: &[u8], width: usize, height: usize, ten_bit: bool, dst: &mut [u8], pitch: usize) -> bool {
    let row = row_bytes(width, ten_bit);
    if width == 0 || height == 0 || nv12.len() < nv12_len(width, height) || pitch < row || dst.len() < needed(height, pitch) {
        return false;
    }
    for (y, src) in nv12.chunks_exact(width).take(height + height / 2).enumerate() {
        let out = &mut dst[y * pitch..y * pitch + row];
        if ten_bit {
            for (o, &v) in out.chunks_exact_mut(2).zip(src) {
                o.copy_from_slice(&((v as u16) << 8).to_le_bytes());
            }
        } else {
            out.copy_from_slice(src);
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nv12_rows_into_a_longer_pitch() {
        // 4 × 2: two rows of brightness, one row of colour pairs.
        let src: Vec<u8> = (1..=12).collect();
        assert_eq!(nv12_len(4, 2), 12);
        let mut dst = vec![0u8; needed(2, 6)];
        assert!(copy(&src, 4, 2, false, &mut dst, 6));
        assert_eq!(dst, vec![1, 2, 3, 4, 0, 0, 5, 6, 7, 8, 0, 0, 9, 10, 11, 12, 0, 0]);
    }

    #[test]
    fn p010_puts_the_value_in_the_top_bits() {
        let src = vec![16u8, 235, 128, 255, 0, 1];
        let mut dst = vec![0u8; needed(2, 4)];
        assert!(copy(&src, 2, 2, true, &mut dst, 4));
        let values: Vec<u16> = dst.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).collect();
        assert_eq!(values, vec![16 << 8, 235 << 8, 128 << 8, 255 << 8, 0, 1 << 8]);
        // As 10-bit levels (P010 keeps them in the top ten bits): 16 → 64, 235 → 940, video range's ends.
        assert_eq!((values[0] >> 6, values[1] >> 6), (64, 940));
    }

    #[test]
    fn p010_frames_as_they_are() {
        let src: Vec<u16> = vec![64 << 6, 940 << 6, 1, 2, 512 << 6, 0xffc0];
        let mut dst = vec![0u8; needed(2, 6)];
        assert!(copy_frame(Frame::P010(&src), 2, 2, true, &mut dst, 6));
        assert_eq!(&dst[0..6], &[0x00, 0x10, 0x00, 0xEB, 0, 0]);
        assert_eq!(&dst[6..10], &[1, 0, 2, 0]);
        assert_eq!(&dst[12..16], &[0x00, 0x80, 0xc0, 0xff]);
        // Never into an 8-bit destination, and the size must match.
        assert!(!copy_frame(Frame::P010(&src), 2, 2, false, &mut dst, 6));
        assert!(!copy_frame(Frame::P010(&src[..5]), 2, 2, true, &mut dst, 6));
        assert!(copy_frame(Frame::Nv12(&[1, 2, 3, 4, 5, 6]), 2, 2, false, &mut dst, 6));
        assert_eq!(&dst[0..2], &[1, 2]);
    }

    #[test]
    fn sizes_that_dont_match_are_refused() {
        let src = vec![0u8; 12];
        let mut dst = vec![0u8; 100];
        assert!(!copy(&src[..11], 4, 2, false, &mut dst, 4));
        assert!(!copy(&src, 4, 2, false, &mut dst, 3));
        assert!(!copy(&src, 4, 2, true, &mut dst, 6));
        assert!(!copy(&src, 4, 2, false, &mut dst[..11], 4));
        assert!(!copy(&src, 0, 2, false, &mut dst, 4));
        assert!(copy(&src, 4, 2, true, &mut dst, 8));
    }
}
