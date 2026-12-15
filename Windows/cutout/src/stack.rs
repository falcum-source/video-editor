//! Stacking two models: SAM 2 says *which* subject (and follows it), an edge model (BEN2) says *where its edge is*
//! (hair, motion blur). A port of `stack`, `select_subject` and `crop_box` in models/benchmark_edges.py, which
//! measures it against known mattes; the Python is the reference, so change both together.
//!
//! All planes are row-major `f32` coverage, 0…1, at the frame's size.

use crate::blur;

/// Pieces of a mask joined side by side (not corner to corner, as scipy's default), numbered from 1; 0 is outside.
pub fn label(mask: &[bool], width: usize, height: usize) -> (Vec<u32>, usize) {
    let mut labels = vec![0u32; mask.len()];
    let mut n = 0u32;
    let mut stack = Vec::new();
    for start in 0..mask.len() {
        if !mask[start] || labels[start] != 0 { continue; }
        n += 1;
        labels[start] = n;
        stack.push(start);
        while let Some(i) = stack.pop() {
            let (x, y) = (i % width, i / width);
            let mut visit = |j: usize| {
                if mask[j] && labels[j] == 0 { labels[j] = n; stack.push(j); }
            };
            if x > 0 { visit(i - 1); }
            if x + 1 < width { visit(i + 1); }
            if y > 0 { visit(i - width); }
            if y + 1 < height { visit(i + width); }
        }
    }
    (labels, n as usize)
}

/// Steps (left, right, up, down) from each pixel to the nearest set one; what repeated dilation with scipy's
/// default cross reaches.
fn city_block(mask: &[bool], width: usize, height: usize) -> Vec<u32> {
    let far = u32::MAX / 2;
    let mut d: Vec<u32> = mask.iter().map(|&m| if m { 0 } else { far }).collect();
    for y in 0..height {
        for x in 0..width {
            let i = y * width + x;
            if x > 0 { d[i] = d[i].min(d[i - 1] + 1); }
            if y > 0 { d[i] = d[i].min(d[i - width] + 1); }
        }
    }
    for y in (0..height).rev() {
        for x in (0..width).rev() {
            let i = y * width + x;
            if x + 1 < width { d[i] = d[i].min(d[i + 1] + 1); }
            if y + 1 < height { d[i] = d[i].min(d[i + width] + 1); }
        }
    }
    d
}

/// For each pixel, the index of the nearest set pixel (straight-line distance), by two sweeps that pass the
/// nearest site along (exact but for rare ties far from any site). Pixels when nothing is set: `usize::MAX`.
fn nearest_site(mask: &[bool], width: usize, height: usize) -> Vec<usize> {
    let mut site: Vec<usize> = mask.iter().enumerate().map(|(i, &m)| if m { i } else { usize::MAX }).collect();
    let dist2 = |i: usize, s: usize| -> u64 {
        if s == usize::MAX { return u64::MAX; }
        let (dx, dy) = ((i % width) as i64 - (s % width) as i64, (i / width) as i64 - (s / width) as i64);
        (dx * dx + dy * dy) as u64
    };
    let relax = |site: &mut Vec<usize>, i: usize, j: usize| {
        let s = site[j];
        if s != usize::MAX && dist2(i, s) < dist2(i, site[i]) { site[i] = s; }
    };
    for y in 0..height {
        for x in 0..width {
            let i = y * width + x;
            if x > 0 { relax(&mut site, i, i - 1); }
            if y > 0 {
                relax(&mut site, i, i - width);
                if x > 0 { relax(&mut site, i, i - width - 1); }
                if x + 1 < width { relax(&mut site, i, i - width + 1); }
            }
        }
        for x in (0..width.saturating_sub(1)).rev() { let i = y * width + x; relax(&mut site, i, i + 1); }
    }
    for y in (0..height).rev() {
        for x in (0..width).rev() {
            let i = y * width + x;
            if x + 1 < width { relax(&mut site, i, i + 1); }
            if y + 1 < height {
                relax(&mut site, i, i + width);
                if x + 1 < width { relax(&mut site, i, i + width + 1); }
                if x > 0 { relax(&mut site, i, i + width - 1); }
            }
        }
        for x in 1..width { let i = y * width + x; relax(&mut site, i, i - 1); }
    }
    site
}

/// Steps from each pixel to the nearest unset one or the frame's edge: a set pixel survives `r` rounds of erosion
/// with scipy's cross (outside the frame counting as unset) when this is more than `r`.
fn steps_to_unset(mask: &[bool], width: usize, height: usize) -> Vec<u32> {
    let mut d = city_block(&mask.iter().map(|&m| !m).collect::<Vec<_>>(), width, height);
    for y in 0..height {
        for x in 0..width {
            let edge = (x + 1).min(width - x).min(y + 1).min(height - y) as u32;
            let i = y * width + x;
            d[i] = d[i].min(edge);
        }
    }
    d
}

/// SAM's mask (`sam`, a probability) refined by the edge model's matte (`edge`): the edge model's pieces that
/// belong to SAM's subject are kept with their faint hair and blur; a neighbour's pieces are dropped whole.
/// `split` (while following, when SAM's mask is the whole subject) also cuts off someone touching the subject.
pub fn stack(sam: &[f32], edge: &[f32], width: usize, height: usize, split: bool) -> Vec<f32> {
    let binary: Vec<bool> = sam.iter().map(|&p| p > 0.5).collect();
    let sam_area = binary.iter().filter(|&&b| b).count().max(1) as f64;
    let solid: Vec<bool> = edge.iter().map(|&a| a > 0.5).collect();
    let (labels, n) = label(&solid, width, height);
    if n == 0 { return sam.to_vec(); }
    let mut inside = vec![0f64; n + 1];
    let mut size = vec![0f64; n + 1];
    for (i, &l) in labels.iter().enumerate() {
        if l > 0 { size[l as usize] += 1.0; if binary[i] { inside[l as usize] += 1.0; } }
    }
    // Only big pieces are judged (a person, an object); small ones (a clump of hair) follow the big one nearest.
    let big: Vec<bool> = (0..=n).map(|l| l > 0 && size[l] >= 0.05 * sam_area).collect();
    let keep: Vec<bool> = (0..=n).map(|l| big[l] && (inside[l] >= 0.3 * size[l] || inside[l] >= 0.3 * sam_area)).collect();
    if !keep.iter().any(|&k| k) { return sam.to_vec(); }
    let big_px: Vec<bool> = labels.iter().map(|&l| big[l as usize]).collect();
    let nearest = nearest_site(&big_px, width, height);
    let mut kept: Vec<bool> = labels.iter().map(|&l| keep[l as usize]).collect();
    let kept_count = kept.iter().filter(|&&k| k).count() as f64;
    let band = 8u32.max((0.06 * kept_count.sqrt()) as u32);
    let mut theirs = vec![false; edge.len()];
    if split {
        // Two people touching are one piece to the edge model. A solid lump of a kept piece well outside SAM's
        // subject (a body, not hair strands, which an opening removes) is someone else: each pixel goes to
        // whichever is nearer, SAM's subject or that lump.
        let from_sam = city_block(&binary, width, height);
        let outside: Vec<bool> = (0..edge.len()).map(|i| kept[i] && from_sam[i] > band).collect();
        let core: Vec<bool> = steps_to_unset(&outside, width, height).iter().map(|&d| d > 4).collect();
        let opened: Vec<bool> = city_block(&core, width, height).iter().map(|&d| d <= 4).collect();
        let (lumps, nl) = label(&opened, width, height);
        let mut lump_size = vec![0f64; nl + 1];
        for &l in &lumps { lump_size[l as usize] += 1.0; }
        let seed: Vec<bool> = lumps.iter().map(|&l| l > 0 && lump_size[l as usize] >= 0.05 * sam_area).collect();
        if seed.iter().any(|&s| s) {
            let sites: Vec<bool> = binary.iter().zip(&seed).map(|(a, b)| *a || *b).collect();
            let owner = nearest_site(&sites, width, height);
            for i in 0..edge.len() {
                if seed[owner[i]] { theirs[i] = true; kept[i] = false; }
            }
        }
    }
    // Faint parts (hair strands, a blur trail) are kept when the nearest big piece is the subject's and they're
    // joined to it through faint foreground, or lie close to it.
    let (faint, nf) = label(&edge.iter().map(|&a| a > 0.02).collect::<Vec<_>>(), width, height);
    let mut touching = vec![false; nf + 1];
    for (i, &k) in kept.iter().enumerate() { if k { touching[faint[i] as usize] = true; } }
    touching[0] = false;
    let near = city_block(&kept, width, height);
    let mut region: Vec<f32> = (0..edge.len()).map(|i| {
        let nearest_kept = nearest[i] != usize::MAX && keep[labels[nearest[i]] as usize] && !theirs[i];
        let joined = touching[faint[i] as usize];
        let r = ((joined || near[i] <= band) && nearest_kept) || kept[i] || binary[i];
        if r { 1.0 } else { 0.0 }
    }).collect();
    let hard = region.clone();
    blur::gaussian(&mut region, width, height, 1, 1.0);
    let sure: Vec<bool> = sam.iter().map(|&p| p > 0.9).collect();
    let sure_count = sure.iter().filter(|&&s| s).count().max(1) as f64;
    let seen = solid.iter().zip(&sure).filter(|(a, b)| **a && **b).count() as f64;
    // Where the edge model doesn't see the object at all (not something it treats as foreground), SAM is trusted.
    let trust_sam = seen / sure_count < 0.2;
    (0..edge.len()).map(|i| {
        let soft = region[i].max(hard[i]);
        let mut a = edge[i] * soft;
        if trust_sam && sure[i] { a = a.max(sam[i]); }
        a.clamp(0.0, 1.0)
    }).collect()
}

/// Which of SAM's candidate masks is the subject meant by a click at (`x`, `y`) pixels: the one that best matches
/// the edge model's piece under the click (a click on a shirt means the person). With no piece there, SAM's most
/// confident candidate.
pub fn select_subject(candidates: &[Vec<f32>], ious: &[f32], edge: &[f32], width: usize, height: usize, x: usize, y: usize) -> usize {
    let solid: Vec<bool> = edge.iter().map(|&a| a > 0.5).collect();
    let (labels, _) = label(&solid, width, height);
    let piece = labels[y.min(height - 1) * width + x.min(width - 1)];
    if piece == 0 {
        return ious.iter().enumerate().fold(0, |b, (i, &v)| if v > ious[b] { i } else { b });
    }
    let mut best = (0, -1.0f64);
    for (i, c) in candidates.iter().enumerate() {
        let (mut both, mut either) = (0usize, 0usize);
        for (j, &p) in c.iter().enumerate() {
            let (m, o) = (p > 0.5, labels[j] == piece);
            if m && o { both += 1; }
            if m || o { either += 1; }
        }
        let iou = both as f64 / either.max(1) as f64;
        if iou > best.1 { best = (i, iou); }
    }
    best.0
}

/// A square around `mask` with 15 % to spare on each side, inside the frame: (x0, y0, x1, y1).
pub fn crop_box(mask: &[bool], width: usize, height: usize) -> (usize, usize, usize, usize) {
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for (i, &m) in mask.iter().enumerate() {
        if m {
            let (x, y) = (i % width, i / width);
            x0 = x0.min(x); y0 = y0.min(y); x1 = x1.max(x + 1); y1 = y1.max(y + 1);
        }
    }
    if x0 == usize::MAX { return (0, 0, width, height); }
    let side = ((x1 - x0).max(y1 - y0) as f64 * 1.3).min(width as f64).min(height as f64);
    let (cx, cy) = ((x0 + x1) as f64 / 2.0, (y0 + y1) as f64 / 2.0);
    let bx = (cx - side / 2.0).clamp(0.0, width as f64 - side) as usize;
    let by = (cy - side / 2.0).clamp(0.0, height as f64 - side) as usize;
    (bx, by, bx + side as usize, by + side as usize)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn disc(w: usize, h: usize, cx: f32, cy: f32, r: f32) -> Vec<f32> {
        (0..w * h).map(|i| {
            let (x, y) = ((i % w) as f32 + 0.5, (i / w) as f32 + 0.5);
            if (x - cx).powi(2) + (y - cy).powi(2) <= r * r { 1.0 } else { 0.0 }
        }).collect()
    }

    #[test]
    fn pieces_join_side_by_side_only() {
        let m = [true, false, false, true, true, false, false, false, true];
        let (l, n) = label(&m, 3, 3);
        assert_eq!(n, 2);
        assert_eq!(l[0], l[4]);
        assert_ne!(l[4], l[8]); // touching only at a corner: separate
    }

    #[test]
    fn nearest_site_is_the_closest() {
        let (w, h) = (40, 30);
        let mut m = vec![false; w * h];
        m[5 * w + 5] = true;
        m[20 * w + 33] = true;
        let s = nearest_site(&m, w, h);
        for i in 0..w * h {
            let d = |j: usize| ((i % w) as i64 - (j % w) as i64).pow(2) + ((i / w) as i64 - (j / w) as i64).pow(2);
            assert!(d(s[i]) <= d(5 * w + 5).min(d(20 * w + 33)));
        }
    }

    #[test]
    fn neighbour_is_dropped_and_faint_hair_kept() {
        let (w, h) = (200, 100);
        let a = disc(w, h, 50.0, 50.0, 25.0);
        let b = disc(w, h, 150.0, 50.0, 25.0);
        let mut edge: Vec<f32> = a.iter().zip(&b).map(|(x, y)| x.max(*y)).collect();
        // A faint strand from the first subject, reaching 15 px beyond its edge.
        for x in 75..90 { edge[50 * w + x] = 0.2; }
        let sam: Vec<f32> = disc(w, h, 50.0, 50.0, 18.0).iter().map(|v| v * 0.95).collect(); // SAM finds the core
        let out = stack(&sam, &edge, w, h, false);
        let sum = |m: &[f32], r: std::ops::Range<usize>| -> f32 { (0..h).flat_map(|y| r.clone().map(move |x| (x, y))).map(|(x, y)| m[y * w + x]).sum() };
        assert_eq!(sum(&out, 110..200), 0.0, "the neighbour leaks in");
        assert!(out[50 * w + 85] > 0.15, "the strand is lost");
        assert!((sum(&out, 0..100) - sum(&a, 0..100) - 15.0 * 0.2).abs() < 3.0);
    }

    #[test]
    fn someone_touching_is_cut_off_while_following() {
        let (w, h) = (240, 100);
        let a = disc(w, h, 70.0, 50.0, 35.0);
        let b = disc(w, h, 170.0, 50.0, 35.0);
        // The two touch through a bridge, so the edge model sees one piece.
        let mut edge: Vec<f32> = a.iter().zip(&b).map(|(x, y)| x.max(*y)).collect();
        for y in 45..55 { for x in 100..140 { edge[y * w + x] = 1.0; } }
        let sam: Vec<f32> = a.iter().map(|v| v * 0.95).collect();
        let joined = stack(&sam, &edge, w, h, false);
        assert!(joined[50 * w + 170] > 0.9, "without split the joined piece is kept whole");
        let out = stack(&sam, &edge, w, h, true);
        let right: f32 = (0..h).flat_map(|y| (125..w).map(move |x| (x, y))).map(|(x, y)| out[y * w + x]).sum();
        assert_eq!(right, 0.0, "the other person is kept");
        let left: f32 = (0..h).flat_map(|y| (0..100).map(move |x| (x, y))).map(|(x, y)| out[y * w + x]).sum();
        let truth: f32 = (0..h).flat_map(|y| (0..100).map(move |x| (x, y))).map(|(x, y)| a[y * w + x]).sum();
        assert!((left - truth).abs() < 5.0, "the subject lost {} pixels", truth - left);
    }

    #[test]
    fn click_on_part_selects_the_whole() {
        let (w, h) = (100, 100);
        let whole = disc(w, h, 50.0, 50.0, 30.0);
        let part = disc(w, h, 50.0, 30.0, 8.0);
        let other = disc(w, h, 80.0, 80.0, 10.0);
        assert_eq!(select_subject(&[part.clone(), whole.clone(), other], &[0.9, 0.8, 0.7], &whole, w, h, 50, 30), 1);
        // Nothing under the click for the edge model: SAM's own choice.
        assert_eq!(select_subject(&[part, whole], &[0.9, 0.8], &vec![0.0; w * h], w, h, 50, 30), 0);
    }

    #[test]
    fn crop_box_is_a_padded_square_inside_the_frame() {
        let (w, h) = (300, 200);
        let mut m = vec![false; w * h];
        for y in 50..100 { for x in 20..60 { m[y * w + x] = true; } }
        assert_eq!(crop_box(&m, w, h), (7, 42, 72, 107));
        assert_eq!(crop_box(&vec![false; w * h], w, h), (0, 0, w, h));
    }
}
