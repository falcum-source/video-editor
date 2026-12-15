//! Copying decoded pictures that already come out in RGBA order (the decoder's colour converter did the work on the
//! graphics chip), so the processor only copies rows. Plain arithmetic: built and tested on every machine.

use crate::media::maths::Crop;

/// Copies the `crop` part of an RGBA picture into tightly packed rows. `first_row` is where the picture's top row
/// starts in `src`, `pitch` the signed distance from one row to the next. With `opaque` every fourth byte becomes
/// 255 (a video converter may leave it undefined). None if the rows would fall outside `src`.
pub fn copy_rgba(src: &[u8], first_row: usize, pitch: isize, crop: Crop, opaque: bool) -> Option<Vec<u8>> {
    let (w, h) = (crop.w as usize, crop.h as usize);
    if w == 0 || h == 0 { return None; }
    let row = w * 4;
    let mut out = vec![0u8; row * h];
    for (y, drow) in out.chunks_exact_mut(row).enumerate() {
        let start = first_row as isize + (y as isize + crop.y as isize) * pitch + crop.x as isize * 4;
        if start < 0 { return None; }
        let start = start as usize;
        drow.copy_from_slice(src.get(start..start + row)?);
        if opaque {
            for px in drow.as_chunks_mut::<4>().0 { px[3] = 0xFF; }
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copies_the_crop_with_padding_and_alpha() {
        // 3×2 picture, pitch 16 (4 bytes of padding per row), alpha 0.
        let mut src = vec![0u8; 32];
        for y in 0..2 {
            for x in 0..3 {
                let i = y * 16 + x * 4;
                src[i..i + 4].copy_from_slice(&[(10 * y + x) as u8, 1, 2, 0]);
            }
        }
        let out = copy_rgba(&src, 0, 16, Crop { x: 1, y: 0, w: 2, h: 2 }, true).unwrap();
        assert_eq!(out, vec![1, 1, 2, 255, 2, 1, 2, 255, 11, 1, 2, 255, 12, 1, 2, 255]);
        let kept = copy_rgba(&src, 0, 16, Crop { x: 0, y: 1, w: 1, h: 1 }, false).unwrap();
        assert_eq!(kept, vec![10, 1, 2, 0]);
    }

    #[test]
    fn bottom_up_and_out_of_range() {
        // Stored bottom-up: the top row is the second in memory.
        let src = vec![1, 1, 1, 1, 2, 2, 2, 2];
        let out = copy_rgba(&src, 4, -4, Crop { x: 0, y: 0, w: 1, h: 2 }, false).unwrap();
        assert_eq!(out, vec![2, 2, 2, 2, 1, 1, 1, 1]);
        assert!(copy_rgba(&src, 0, 4, Crop { x: 0, y: 0, w: 1, h: 3 }, false).is_none());
        assert!(copy_rgba(&src, 0, -4, Crop { x: 0, y: 0, w: 1, h: 2 }, false).is_none());
        assert!(copy_rgba(&src, 0, 4, Crop { x: 0, y: 0, w: 0, h: 2 }, false).is_none());
    }
}
