//! Lining recordings up by their sound, as in Core/Sources/EditorCore/AudioSync.swift (an external microphone and
//! the camera, or the angles of a multicam shoot). Two stages:
//! 1. Coarse: each sound's loudness every 10 ms, in dB with its slow drift taken out, cross-correlated over every
//!    lag with FFTs, each lag scored by the Pearson correlation over the overlap.
//! 2. Fine: the samples themselves, around that lag (±15 ms), over up to three stretches of a few seconds, correlated
//!    directly and the peak placed between samples. Its sign is ignored (a microphone wired the other way round).
//!
//! The confidence says how clearly the best lag stands out from the next best (≥ 0.25 s away). For a multicam
//! sequence, `offsets` gives each file's start in the first one's time: `MulticamSync::Timecode` with those times
//! lines them up (Swift's `MulticamSync.offsets`).

use crate::beats::{group_leaders, AnalysisSignal};
use crate::edits::{EditError, EditResult, PlaceMode};
use crate::fft::RadixTwoFft;
use crate::model::*;
use crate::time::Time;

/// Where one recording sits against another.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AudioSyncResult {
    /// Where the other recording's start is in the reference's own time (negative: it started earlier).
    pub offset: Time,
    /// 0…1: how sure the match is. Under ~0.3, don't trust it.
    pub confidence: f64,
    /// The coarse stage's best correlation (−1…1).
    pub correlation: f64,
}

impl AudioSyncResult {
    /// Below this the interface should ask before applying.
    pub const TRUSTWORTHY: f64 = 0.3;
}

/// The loudness curve's rate for the coarse stage.
pub const ENVELOPE_RATE: f64 = 100.0;

/// Where `other` starts in `reference`'s time. `max_lag`: the furthest apart they can be (None: any). None when
/// either is silent or too short.
pub fn offset(other: &AnalysisSignal, reference: &AnalysisSignal, max_lag: Option<Time>) -> Option<AudioSyncResult> {
    if other.is_empty() || reference.is_empty() { return None; }
    let (refe, oth) = (envelope(reference), envelope(other));
    if refe.len() < 4 || oth.len() < 4 { return None; }
    let shorter = refe.len().min(oth.len()) as i64;
    let min_overlap = (ENVELOPE_RATE as i64).max(((5.0 * ENVELOPE_RATE) as i64).min(shorter / 2));
    let bound = max_lag.map(|l| (l.as_seconds() * ENVELOPE_RATE).ceil() as i64);
    let scores = pearson_by_lag(&refe, &oth, min_overlap.min(shorter));
    // Each lag judged by how unlikely its correlation is by chance for its overlap (Fisher's z × √n).
    let (nr, no) = (refe.len() as i64, oth.len() as i64);
    let overlap = |lag: i64| no.min(nr - lag) - (-lag).max(0);
    let mut best: Option<(i64, f64, f64)> = None;
    let mut significance = vec![f64::NEG_INFINITY; scores.len()];
    for (i, &r) in scores.iter().enumerate() {
        if !r.is_finite() { continue; }
        let lag = i as i64 - (no - 1);
        if bound.is_some_and(|b| lag.abs() > b) { continue; }
        let sig = r.clamp(-0.999999, 0.999999).atanh() * (overlap(lag) as f64).sqrt();
        significance[i] = sig;
        if best.is_none_or(|b| sig > b.2) { best = Some((lag, r, sig)); }
    }
    let (lag, r, sig) = best?;
    if sig <= 0.0 { return None; }
    let away = (0.25 * ENVELOPE_RATE) as i64;
    let mut second = 0f64;
    for (i, &s) in significance.iter().enumerate() {
        if s.is_finite() && (i as i64 - (no - 1) - lag).abs() > away { second = second.max(s); }
    }
    let confidence = confidence_from(r, sig, second);
    // The fine stage, on the samples (only when both were read at the same rate).
    let mut seconds = lag as f64 / ENVELOPE_RATE;
    if reference.sample_rate == other.sample_rate {
        let around = (seconds * other.sample_rate).round() as i64;
        let radius = (0.015 * other.sample_rate).ceil() as i64;
        if let Some(fine) = fine_lag(&reference.samples, &other.samples, around, radius, other.sample_rate) {
            seconds = fine / other.sample_rate;
        }
    }
    Some(AudioSyncResult { offset: Time::seconds(seconds), confidence, correlation: r })
}

/// Several recordings against the first: one result per recording (the first is zero, sure).
pub fn offsets(signals: &[AnalysisSignal], max_lag: Option<Time>) -> Vec<Option<AudioSyncResult>> {
    let Some(reference) = signals.first() else { return vec![] };
    signals
        .iter()
        .enumerate()
        .map(|(i, s)| {
            if i == 0 { Some(AudioSyncResult { offset: Time::ZERO, confidence: 1.0, correlation: 1.0 }) } else { offset(s, reference, max_lag) }
        })
        .collect()
}

/// The best lag's correlation times how far its significance stands above the next best lag's: twice as
/// significant or more counts fully.
pub(crate) fn confidence_from(r: f64, best: f64, second: f64) -> f64 {
    if best <= 0.0 || r <= 0.0 { return 0.0; }
    let distinct = (best - second.max(0.0)) / best;
    (r * (2.0 * distinct).min(1.0)).clamp(0.0, 1.0)
}

/// The loudness every 10 ms in dB (−80 floor), minus its average over the second around it.
pub fn envelope(s: &AnalysisSignal) -> Vec<f32> {
    let hop = ((s.sample_rate / ENVELOPE_RATE).round() as usize).max(1);
    let count = s.samples.len() / hop;
    if count == 0 { return vec![]; }
    let x = &s.samples;
    let db: Vec<f32> = (0..count)
        .map(|i| {
            let mut sum = 0f32;
            for v in &x[i * hop..(i + 1) * hop] { sum += v * v; }
            let rms = (sum / hop as f32).sqrt();
            (20.0 * rms.max(1e-6).log10()).max(-80.0)
        })
        .collect();
    let half = (ENVELOPE_RATE / 2.0) as usize;
    let mut prefix = vec![0f64; count + 1];
    for i in 0..count { prefix[i + 1] = prefix[i] + db[i] as f64; }
    (0..count)
        .map(|i| {
            let a = i.saturating_sub(half);
            let b = count.min(i + half + 1);
            db[i] - ((prefix[b] - prefix[a]) / (b - a) as f64) as f32
        })
        .collect()
}

/// For every lag L from −(other.len − 1) to reference.len − 1: the Pearson correlation of other[i] with
/// reference[i + L] over their overlap (NaN where it is shorter than `min_overlap` or flat). The products come from
/// one FFT cross-correlation, the means and spreads from running sums.
pub(crate) fn pearson_by_lag(reference: &[f32], other: &[f32], min_overlap: i64) -> Vec<f64> {
    let (nr, no) = (reference.len(), other.len());
    let mut fft = RadixTwoFft::new(nr + no);
    let m = fft.size();
    let mut a = vec![0f32; m];
    let mut b = vec![0f32; m];
    a[..nr].copy_from_slice(reference);
    b[..no].copy_from_slice(other);
    let bins = m / 2 + 1;
    let (mut ar, mut ai, mut br, mut bi) = (vec![0f32; bins], vec![0f32; bins], vec![0f32; bins], vec![0f32; bins]);
    fft.forward(&a, &mut ar, &mut ai);
    fft.forward(&b, &mut br, &mut bi);
    // A · conj(B): the inverse is c[L] = Σ a[i + L] b[i], negative lags wrapped to the end.
    let (mut cr, mut ci) = (vec![0f32; bins], vec![0f32; bins]);
    for k in 0..bins {
        cr[k] = ar[k] * br[k] + ai[k] * bi[k];
        ci[k] = ai[k] * br[k] - ar[k] * bi[k];
    }
    let mut c = vec![0f32; m];
    fft.inverse(&cr, &ci, &mut c);
    let sums = |x: &[f32]| {
        let mut s = vec![0f64; x.len() + 1];
        let mut q = vec![0f64; x.len() + 1];
        for i in 0..x.len() {
            s[i + 1] = s[i] + x[i] as f64;
            q[i + 1] = q[i] + x[i] as f64 * x[i] as f64;
        }
        (s, q)
    };
    let (rs, rq) = sums(reference);
    let (os, oq) = sums(other);
    let (nr, no, m) = (nr as i64, no as i64, m as i64);
    let mut out = vec![f64::NAN; (nr + no - 1).max(0) as usize];
    for lag in -(no - 1)..=(nr - 1) {
        let from = (-lag).max(0);
        let to = no.min(nr - lag);
        let n = to - from;
        if n < min_overlap.max(2) { continue; }
        let (f, t) = (from as usize, to as usize);
        let (fl, tl) = ((from + lag) as usize, (to + lag) as usize);
        let (sx, sxx) = (os[t] - os[f], oq[t] - oq[f]);
        let (sy, syy) = (rs[tl] - rs[fl], rq[tl] - rq[fl]);
        let sxy = c[((lag + m) % m) as usize] as f64;
        let nn = n as f64;
        let (vx, vy) = (sxx - sx * sx / nn, syy - sy * sy / nn);
        if !(vx > 1e-9 * nn && vy > 1e-9 * nn) { continue; }
        out[(lag + no - 1) as usize] = (sxy - sx * sy / nn) / (vx * vy).sqrt();
    }
    out
}

/// The lag (other[i] against reference[i + lag], in samples, between samples) within `radius` of `around` where the
/// samples match best (|correlation|), over up to three stretches of ≤ 4 s spread over the overlap.
pub(crate) fn fine_lag(reference: &[f32], other: &[f32], around: i64, radius: i64, rate: f64) -> Option<f64> {
    let from = (-around + radius).max(0);
    let to = (other.len() as i64).min(reference.len() as i64 - around - radius);
    if to - from < 64 { return None; }
    let span = to - from;
    let chunk = ((4.0 * rate) as i64).min((span / 3).max(64));
    let pieces = if span >= 3 * chunk { 3 } else { 1 };
    let starts: Vec<i64> = (0..pieces)
        .map(|p| {
            let centre = from + span * (2 * p + 1) / (2 * pieces);
            (centre - chunk / 2).max(from).min(to - chunk)
        })
        .collect();
    let mut scores = vec![0f64; (2 * radius + 1) as usize];
    for (k, lag) in ((around - radius)..=(around + radius)).enumerate() {
        let (mut sx, mut sy, mut sxx, mut syy, mut sxy, mut n) = (0f64, 0f64, 0f64, 0f64, 0f64, 0f64);
        for &s in &starts {
            let (mut px, mut py, mut pxx, mut pyy, mut pxy) = (0f32, 0f32, 0f32, 0f32, 0f32);
            for i in s..s + chunk {
                let x = other[i as usize];
                let y = reference[(i + lag) as usize];
                px += x;
                py += y;
                pxx += x * x;
                pyy += y * y;
                pxy += x * y;
            }
            sx += px as f64;
            sy += py as f64;
            sxx += pxx as f64;
            syy += pyy as f64;
            sxy += pxy as f64;
            n += chunk as f64;
        }
        let (vx, vy) = (sxx - sx * sx / n, syy - sy * sy / n);
        scores[k] = if vx > 0.0 && vy > 0.0 { ((sxy - sx * sy / n) / (vx * vy).sqrt()).abs() } else { 0.0 };
    }
    // The first of equal best, as Swift's `max(by:)`.
    let mut best = 0;
    for i in 0..scores.len() { if scores[i] > scores[best] { best = i; } }
    if scores[best] <= 0.0 { return None; }
    let mut lag = (around - radius + best as i64) as f64;
    if best > 0 && best < scores.len() - 1 {
        let (a, b, c) = (scores[best - 1], scores[best], scores[best + 1]);
        let d = a - 2.0 * b + c;
        if d < 0.0 { lag += (0.5 * (a - c) / d).clamp(-0.5, 0.5); }
    }
    Some(lag)
}

impl Project {
    /// Where a clip should start so that its sound lines up with `reference_id`'s, given where its file starts in the
    /// reference's file (`AudioSyncResult::offset`). On frames. `OutOfRange` when either clip is a freeze frame,
    /// reversed or ramped, or the two play at different speeds.
    pub fn synced_start(&self, clip_id: Id, reference_id: Id, offset: Time) -> EditResult<Time> {
        let (Some(clip), Some(reference)) = (self.clip(clip_id), self.clip(reference_id)) else { return Err(EditError::NoSuchClip) };
        if clip.is_remapped() || reference.is_remapped() || clip.speed != reference.speed { return Err(EditError::OutOfRange); }
        // The moment the clip starts on is `clip.source_start` in its file: `+ offset` in the reference's.
        Ok(self.settings.frame_rate.snap(reference.timeline_time_at_source(clip.source_start + offset)))
    }

    /// Moves each clip (with its linked clips) so that its sound lines up with the reference clip's: `offsets` gives,
    /// per clip, where its file starts in the reference's file. A clip that would start before the timeline's start
    /// loses its head instead. Every clip stays on its track; `NoRoom` when another clip is in the way there (nothing
    /// changes). Gives the clips moved.
    pub fn sync_clips(&mut self, reference_id: Id, offsets: &[(Id, Time)]) -> EditResult<Vec<Id>> {
        let reference = self.clip(reference_id).ok_or(EditError::NoSuchClip)?;
        let reference_link = reference.link_id;
        // The reference's own linked clips stay where they are with it.
        let mut named: Vec<Id> = offsets
            .iter()
            .map(|o| o.0)
            .filter(|&id| id != reference_id && (reference_link.is_none() || self.clip(id).and_then(|c| c.link_id) != reference_link))
            .collect();
        named.sort_by_key(|id| id.to_string().to_uppercase());
        named.dedup();
        let ids = group_leaders(self, &named)?;
        let offset_of = |id: Id| offsets.iter().find(|o| o.0 == id).map(|o| o.1);
        self.transact(|p| {
            let mut moved = vec![];
            for id in ids {
                let Some(offset) = offset_of(id).or_else(|| p.linked_clips(id).iter().find_map(|c| offset_of(c.id))) else { continue };
                let mut start = p.synced_start(id, reference_id, offset)?;
                let (Some(clip), Some(at)) = (p.clip(id).cloned(), p.locate(id)) else { continue };
                if start == clip.start { continue; }
                if start < Time::ZERO {
                    // Its head plays before the timeline starts: trimmed off.
                    let cut = Time::ZERO - start;
                    if cut >= clip.duration { return Err(EditError::NoRoom); }
                    let trimmed = p.trim_start(id, clip.start + cut)?;
                    if trimmed.start != clip.start + cut { return Err(EditError::NoRoom); }
                    start = Time::ZERO;
                }
                let track = p.tracks[at.0].id;
                let placed = p.move_clip(id, track, start, PlaceMode::NearestFree)?;
                if placed.start != start { return Err(EditError::NoRoom); }
                moved.push(id);
            }
            Ok(moved)
        })
    }
}
