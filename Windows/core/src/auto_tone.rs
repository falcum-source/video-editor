//! Lumetri's "Auto" in the Basic correction (AutoTone.swift): from a frame's statistics, values for exposure,
//! contrast, whites, blacks, temperature and tint. Plain numbers in, numbers out, so both cores give the same answer
//! for the same frame; the app measures the frame (`FrameColorStats::measure`) and applies the result with
//! `apply_auto_tone`, one undo step.

use crate::color::{hsv_of, luma};
use crate::color_keyframes::ColorParameter;
use crate::edits::EditResult;
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// What Auto needs to know about a frame (display colours 0…1).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FrameColorStats {
    /// How many pixels have each luma, 0…1 in equal bins (256 when measured).
    pub luma_histogram: Vec<f64>,
    /// The average colour of the shadows (luma below ⅓), the midtones and the highlights (above ⅔); a zone with no
    /// pixels is the grey in its middle.
    pub shadows: [f64; 3],
    pub midtones: [f64; 3],
    pub highlights: [f64; 3],
}

impl FrameColorStats {
    pub const BINS: usize = 256;

    /// Measures colours (each red, green, blue 0…1; others are clamped, ones that aren't numbers skipped).
    pub fn measure(colors: &[[f64; 3]]) -> FrameColorStats {
        let mut histogram = vec![0.0; Self::BINS];
        let (mut sums, mut counts) = ([[0.0; 3]; 3], [0.0; 3]);
        for raw in colors.iter().filter(|c| c.iter().all(|v| v.is_finite())) {
            let c = raw.map(|v| v.clamp(0.0, 1.0));
            let y = luma(c);
            histogram[((y * Self::BINS as f64) as usize).min(Self::BINS - 1)] += 1.0;
            let zone = if y < 1.0 / 3.0 { 0 } else if y <= 2.0 / 3.0 { 1 } else { 2 };
            for k in 0..3 { sums[zone][k] += c[k]; }
            counts[zone] += 1.0;
        }
        let middles = [1.0 / 6.0, 0.5, 5.0 / 6.0];
        let average = |z: usize| if counts[z] > 0.0 { sums[z].map(|v| v / counts[z]) } else { [middles[z]; 3] };
        FrameColorStats { luma_histogram: histogram, shadows: average(0), midtones: average(1), highlights: average(2) }
    }

    /// The luma below which `share` of the pixels are (0…1), in the middle of the bin it falls in; None when the
    /// histogram is empty.
    pub fn luma_at_share(&self, share: f64) -> Option<f64> {
        let count = |n: f64| if n.is_finite() { n.max(0.0) } else { 0.0 };
        let total: f64 = self.luma_histogram.iter().map(|&n| count(n)).sum();
        if total <= 0.0 || self.luma_histogram.is_empty() { return None; }
        let want = share.clamp(0.0, 1.0) * total;
        let bins = self.luma_histogram.len() as f64;
        let mut seen = 0.0;
        for (i, &n) in self.luma_histogram.iter().enumerate() {
            seen += count(n);
            if seen >= want && seen > 0.0 { return Some((i as f64 + 0.5) / bins); }
        }
        Some((bins - 0.5) / bins)
    }
}

/// The basic values Auto suggests; each 0 (or contrast 1) when the frame needs no change there.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct AutoTone { pub exposure: f64, pub contrast: f64, pub whites: f64, pub blacks: f64, pub temperature: f64, pub tint: f64 }

impl Default for AutoTone {
    fn default() -> Self { AutoTone { exposure: 0.0, contrast: 1.0, whites: 0.0, blacks: 0.0, temperature: 0.0, tint: 0.0 } }
}

fn small(v: f64, below: f64) -> f64 { if v.abs() < below { 0.0 } else { v } }

impl AutoTone {
    /// The rule (AutoTone.suggest): exposure brings the median luma to `midtone` without pushing the brightest
    /// 0.5 % past 0.98 (±2 stops); whites put the brightest 0.5 % at 0.95 and blacks the darkest at 0.03; contrast
    /// opens or closes the middle 80 % of tones towards a spread of 0.6; temperature and tint make the midtones and
    /// highlights grey on average unless the frame is strongly coloured. Changes too small to see are left out.
    pub fn suggest(stats: &FrameColorStats, midtone: f64) -> AutoTone {
        let (Some(median), Some(black), Some(white), Some(low), Some(high)) = (stats.luma_at_share(0.5), stats.luma_at_share(0.005),
            stats.luma_at_share(0.995), stats.luma_at_share(0.1), stats.luma_at_share(0.9)) else { return AutoTone::default() };
        let mut out = AutoTone::default();
        let mut ev = if median > 0.01 { 2.2 * (midtone / median).log2() } else { 0.0 };
        if white > 0.01 { ev = ev.min(2.2 * (0.98 / white).log2()); }
        ev = ev.clamp(-2.0, 2.0);
        out.exposure = if ev.abs() < 0.05 { 0.0 } else { ev };
        let scale = 2f64.powf(out.exposure / 2.2);

        let (w, b) = (white * scale, black * scale);
        if w > 0.5 { out.whites = small(((0.95 - w) / 0.15).clamp(-1.0, 1.0), 0.05); }
        if b < 0.5 { out.blacks = small(((0.03 - b) / 0.15).clamp(-1.0, 1.0), 0.05); }

        let spread = (high - low) * scale;
        out.contrast = 1.0 + small(((0.6 - spread) * 0.8).clamp(-0.3, 0.4), 0.03);

        let average = [0, 1, 2].map(|k| (stats.midtones[k] + stats.highlights[k]) / 2.0);
        if hsv_of(average).1 < 0.35 {
            out.temperature = small(((average[2] - average[0]) * 2.5).clamp(-1.0, 1.0), 0.03);
            out.tint = small(((average[1] - (average[0] + average[2]) / 2.0) * 3.0).clamp(-1.0, 1.0), 0.03);
        }
        out
    }
}

impl Project {
    /// Applies what Auto suggests to a clip's basic correction and tone (whites, blacks), each kept in range. An
    /// animated number gets a keyframe at `time` (a timeline time inside the clip); the others are set.
    pub fn apply_auto_tone(&mut self, tone: &AutoTone, clip_id: Id, time: Option<Time>) -> EditResult<()> {
        use ColorParameter as P;
        for (p, v) in [(P::Exposure, tone.exposure), (P::Contrast, tone.contrast), (P::Temperature, tone.temperature),
                       (P::Tint, tone.tint), (P::Whites, tone.whites), (P::Blacks, tone.blacks)] {
            self.set_color_value(p, v, clip_id, time)?;
        }
        Ok(())
    }
}
