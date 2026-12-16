//! The timeline maths of an export, with nothing of Windows in it, so it is tested on any machine: which clips are
//! on screen at a time, transitions, fades, where a picture lands in the frame, how loud a clip is, and the times
//! of frames and sound samples. The rules are the iPad app's (RenderPlan.swift, Looks.swift, Loudness.swift,
//! Compositor.swift): the same project exports the same on both.

use editor_core::{Clip, ClipTransform, Easing, FitMode, FrameRate, MediaKind, Project, Time, TimeRange, TrackKind, TransitionKind};

/// The sound written to the file: 48 kHz stereo.
pub const SAMPLE_RATE: u32 = 48_000;
/// One sample at 48 kHz is exactly this many flicks.
pub const FLICKS_PER_SAMPLE: i64 = Time::PER_SECOND / SAMPLE_RATE as i64;

// MARK: Times

/// How many frames the export has: every frame that starts before the project's end.
pub fn frame_count(duration: Time, rate: FrameRate) -> i64 {
    let f = rate.frame().0;
    if duration.0 <= 0 { 0 } else { (duration.0 + f - 1) / f }
}

pub fn frame_time(n: i64, rate: FrameRate) -> Time { Time(n * rate.frame().0) }

/// A time in Media Foundation's 100 ns steps (70.56 flicks each), rounded to the nearest.
pub fn to_100ns(t: Time) -> i64 { div_round(t.0 as i128 * 10_000_000, Time::PER_SECOND as i128) }

pub fn from_100ns(v: i64) -> Time { Time(div_round(v as i128 * Time::PER_SECOND as i128, 10_000_000)) }

fn div_round(n: i128, d: i128) -> i64 { (n + d / 2).div_euclid(d) as i64 }

/// The 48 kHz sample a time falls in. Floored, so the sound of one frame ends exactly where the next one's starts.
pub fn sample_index(t: Time) -> i64 { t.0.div_euclid(FLICKS_PER_SAMPLE) }

/// Where a 48 kHz sample starts, in 100 ns steps.
pub fn sample_to_100ns(s: i64) -> i64 { div_round(s as i128 * 10_000_000, SAMPLE_RATE as i128) }

// MARK: Transitions

/// A transition as it plays: `Project.playedTransitions` in Looks.swift.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PlayedTransition {
    pub kind: TransitionKind,
    /// How the change speeds up and slows down.
    pub easing: Easing,
    /// Indexes of the two clips in their track.
    pub outgoing: usize,
    pub incoming: usize,
    pub window: TimeRange,
}

/// The transitions of one track as they play, in order. A transition is centred on the cut and never reaches back
/// into the one before it (a short clip between two long transitions).
pub fn played_transitions(project: &Project, track: usize) -> Vec<PlayedTransition> {
    let Some(t) = project.tracks.get(track) else { return vec![] };
    let clips = &t.clips;
    let rate = project.settings.frame_rate;
    let frame = rate.frame();
    let mut out: Vec<PlayedTransition> = vec![];
    for i in 1..clips.len() {
        let Some(transition) = clips[i].transition_in else { continue };
        if clips[i - 1].end() != clips[i].start { continue; }
        if !clips[i - 1].enabled || !clips[i].enabled { continue; }
        let free = clips[i].start - clips[i - 1].start.max(out.last().map(|p| p.window.end()).unwrap_or(Time::ZERO));
        let mut d = rate.floor(transition.duration.min(clips[i - 1].duration).min(clips[i].duration).min(Time(free.0 * 2 + 1)));
        while d > Time::ZERO && rate.floor(Time(d.0 / 2)) > free { d -= frame; }
        if d < frame { continue; }
        let start = clips[i].start - rate.floor(Time(d.0 / 2));
        out.push(PlayedTransition { kind: transition.kind, easing: transition.easing, outgoing: i - 1, incoming: i, window: TimeRange::new(start, d) });
    }
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role { Outgoing, Incoming }

/// A layer's part in a transition.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LayerTransition {
    pub kind: TransitionKind,
    pub role: Role,
    pub window: TimeRange,
    pub easing: Easing,
}

impl LayerTransition {
    pub fn progress(&self, t: Time) -> f64 {
        if self.window.duration <= Time::ZERO { return 1.0; }
        ((t - self.window.start).0 as f64 / self.window.duration.0 as f64).clamp(0.0, 1.0)
    }

    /// `progress` through the transition's easing, 0…1: what is drawn by (`easedProgress`).
    pub fn eased_progress(&self, t: Time) -> f64 { TransitionKind::ease(self.progress(t), self.easing) }
}

/// How a transition changes one of its two layers at a time (Compositor.swift).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TransitionLook {
    /// False: the layer isn't drawn at all (a dip shows one clip at a time).
    pub shown: bool,
    /// Multiplies the layer's strength (a dissolve fades the incoming clip in over the outgoing one).
    pub strength: f64,
    /// A dip's colour (0 black, 1 white) and how much of it covers the picture.
    pub dip: Option<(f32, f32)>,
    /// A wipe shows the incoming clip only between these two fractions of the frame's width.
    pub wipe: Option<(f64, f64)>,
    /// One of the newer kinds, drawn on the placed picture (render/transitions.rs): its eased progress.
    pub moving: Option<f64>,
}

impl TransitionLook {
    pub const NONE: TransitionLook = TransitionLook { shown: true, strength: 1.0, dip: None, wipe: None, moving: None };
}

pub fn transition_look(tr: &LayerTransition, t: Time) -> TransitionLook {
    let p = tr.eased_progress(t);
    let incoming = tr.role == Role::Incoming;
    let mut look = TransitionLook::NONE;
    match tr.kind {
        TransitionKind::CrossDissolve => if incoming { look.strength = p },
        TransitionKind::DipToBlack | TransitionKind::DipToWhite => {
            // The outgoing clip in the first half, the incoming one in the second.
            if (tr.role == Role::Outgoing) != (p < 0.5) { look.shown = false; }
            let white = if tr.kind == TransitionKind::DipToWhite { 1.0 } else { 0.0 };
            look.dip = Some((white, (1.0 - (2.0 * p - 1.0).abs()) as f32));
        }
        TransitionKind::WipeLeft => if incoming { look.wipe = Some((1.0 - p, 1.0)) },
        TransitionKind::WipeRight => if incoming { look.wipe = Some((0.0, p)) },
        _ => look.moving = Some(p),
    }
    look
}

// MARK: What is on screen

/// One picture drawn in a frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Layer {
    /// Indexes into `project.tracks` and that track's clips.
    pub track: usize,
    pub clip: usize,
    pub transition: Option<LayerTransition>,
}

/// The project's video tracks and their transitions, worked out once for the whole export.
pub struct Timeline {
    /// Visible video tracks, lowest layer first.
    video: Vec<usize>,
    /// Per project track.
    transitions: Vec<Vec<PlayedTransition>>,
    duration: Time,
}

impl Timeline {
    pub fn new(project: &Project) -> Timeline {
        let video = (0..project.tracks.len())
            .filter(|&i| project.tracks[i].kind == TrackKind::Video && !project.tracks[i].hidden)
            .collect();
        let transitions = (0..project.tracks.len()).map(|i| played_transitions(project, i)).collect();
        Timeline { video, transitions, duration: project.duration() }
    }

    pub fn transitions(&self, track: usize) -> &[PlayedTransition] { &self.transitions[track] }

    /// What is drawn at a time, lowest first. During a transition both its clips are listed, the outgoing first;
    /// either may be shown past its own edge.
    pub fn layers_at(&self, project: &Project, t: Time) -> Vec<Layer> {
        let mut out = vec![];
        if t < Time::ZERO || t >= self.duration { return out; }
        for &track in &self.video {
            let played = &self.transitions[track];
            let i = played.partition_point(|p| p.window.end() <= t);
            if let Some(p) = played.get(i).filter(|p| p.window.start <= t) {
                for (clip, role) in [(p.outgoing, Role::Outgoing), (p.incoming, Role::Incoming)] {
                    out.push(Layer { track, clip, transition: Some(LayerTransition { kind: p.kind, role, window: p.window, easing: p.easing }) });
                }
                continue;
            }
            let clips = &project.tracks[track].clips;
            let i = clips.partition_point(|c| c.end() <= t);
            if clips.get(i).is_some_and(|c| c.start <= t) {
                out.push(Layer { track, clip: i, transition: None });
            }
        }
        // A switched-off clip keeps its time but shows nothing.
        out.retain(|l| project.tracks[l.track].clips[l.clip].enabled);
        out
    }
}

/// How much of a clip shows at a time: its (keyframed) opacity, faded in and out (`FrameLayer.strength`).
pub fn strength(clip: &Clip, t: Time) -> f64 {
    let mut a = crate::render::keyframes::opacity_at(clip, t);
    if clip.fade_in > Time::ZERO && t < clip.start + clip.fade_in {
        a *= ((t - clip.start).0 as f64 / clip.fade_in.0 as f64).clamp(0.0, 1.0);
    }
    if clip.fade_out > Time::ZERO && t > clip.end() - clip.fade_out {
        a *= ((clip.end() - t).0 as f64 / clip.fade_out.0 as f64).clamp(0.0, 1.0);
    }
    a
}

// MARK: Where a picture goes

/// x' = a·x + b·y + tx, y' = c·x + d·y + ty. Pixels, y pointing down.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Affine { pub a: f64, pub b: f64, pub c: f64, pub d: f64, pub tx: f64, pub ty: f64 }

impl Affine {
    pub fn apply(&self, x: f64, y: f64) -> (f64, f64) { (self.a * x + self.b * y + self.tx, self.c * x + self.d * y + self.ty) }

    pub fn inverse(&self) -> Option<Affine> {
        let det = self.a * self.d - self.b * self.c;
        if !det.is_finite() || det.abs() < 1e-12 { return None; }
        let (a, b, c, d) = (self.d / det, -self.b / det, -self.c / det, self.a / det);
        Some(Affine { a, b, c, d, tx: -(a * self.tx + b * self.ty), ty: -(c * self.tx + d * self.ty) })
    }

    /// The same placement for a picture `f` times smaller (a picture halved before drawing).
    pub fn for_smaller(&self, f: f64) -> Affine {
        Affine { a: self.a * f, b: self.b * f, c: self.c * f, d: self.d * f, ..*self }
    }

    /// Frame pixels per picture pixel along the picture's own width and height.
    pub fn scales(&self) -> (f64, f64) { (self.a.hypot(self.c), self.b.hypot(self.d)) }
}

/// How much a picture is scaled across and down to size it to the frame by a fit mode (its own scale aside).
/// `original`: the picture's width at one file pixel per project pixel, in frame widths (0: unknown, drawn as Fit).
pub fn base_scale(src: (f64, f64), frame: (f64, f64), fit: FitMode, original: f64) -> (f64, f64) {
    if src.0 <= 0.0 || src.1 <= 0.0 { return (1.0, 1.0); }
    let (across, down) = (frame.0 / src.0, frame.1 / src.1);
    let inside = across.min(down);
    match fit {
        FitMode::Fit => (inside, inside),
        FitMode::Fill => (across.max(down), across.max(down)),
        FitMode::Stretch => (across, down),
        FitMode::Original => {
            if !(original > 0.0 && original.is_finite()) { return (inside, inside); }
            let s = frame.0 * original / src.0;
            (s, s)
        }
    }
}

/// Where a picture of size `src` goes in the frame: sized by its fit mode, then the clip's own scale, turn
/// (clockwise) and position (frame widths and heights from the centre, y down). Maps picture pixels to frame pixels.
pub fn placement(src: (f64, f64), frame: (f64, f64), t: &ClipTransform, original: f64) -> Affine {
    let (bx, by) = base_scale(src, frame, t.fit, original);
    let (sx, sy) = (bx * t.scale, by * t.scale);
    let (sin, cos) = t.rotation.to_radians().sin_cos();
    // Stretched before it is turned, as on the iPad.
    let (a, b, c, d) = (cos * sx, -sin * sy, sin * sx, cos * sy);
    let (cx, cy) = (src.0 / 2.0, src.1 / 2.0);
    let (px, py) = (frame.0 * (0.5 + t.x), frame.1 * (0.5 + t.y));
    Affine { a, b, c, d, tx: px - (a * cx + b * cy), ty: py - (c * cx + d * cy) }
}

// MARK: Sound

/// How loud a clip is over time (`Clip.loudness` without keyframes): its volume, faded in and out, or crossfaded
/// under its transitions. It sounds from `first` to `last`, which may reach past its edges for transitions.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Envelope {
    pub first: Time,
    pub last: Time,
    rise: Option<TimeRange>,
    fall: Option<TimeRange>,
    volume: f64,
}

impl Envelope {
    pub fn new(clip: &Clip, transition_in: Option<TimeRange>, transition_out: Option<TimeRange>) -> Option<Envelope> {
        let mut rise = transition_in.or((clip.fade_in > Time::ZERO).then(|| TimeRange::new(clip.start, clip.fade_in)));
        let mut fall = transition_out
            .or((clip.fade_out > Time::ZERO).then(|| TimeRange::new(clip.end() - clip.fade_out, clip.fade_out)));
        // A fall that starts before the rise is over starts where it ends.
        if let (Some(r), Some(f)) = (rise, fall) {
            if f.start < r.end() {
                fall = (f.end() > r.end()).then(|| TimeRange::new(r.end(), f.end() - r.end()));
                if r.duration <= Time::ZERO { rise = None; }
            }
        }
        let first = rise.map(|r| r.start).unwrap_or(clip.start);
        let last = fall.map(|f| f.end()).unwrap_or(clip.end());
        // Silent all along: no keyframe louder than 0, or (with none) a volume of 0.
        let silent = match crate::media::audio_fx::VolumeCurve::of(clip) {
            Some(curve) => curve.loudest() <= 0.0,
            None => clip.volume.is_nan() || clip.volume <= 0.0,
        };
        if last <= first || silent { return None; }
        let volume = if clip.volume.is_finite() { clip.volume.clamp(0.0, 4.0) } else { 0.0 };
        Some(Envelope { first, last, rise, fall, volume })
    }

    pub fn gain(&self, t: Time) -> f64 {
        if t < self.first || t > self.last { return 0.0; }
        let mut g = self.volume;
        if let Some(r) = self.rise.filter(|r| r.duration > Time::ZERO && t < r.end()) {
            g *= ((t - r.start).0 as f64 / r.duration.0 as f64).clamp(0.0, 1.0);
        }
        if let Some(f) = self.fall.filter(|f| f.duration > Time::ZERO && t > f.start) {
            g *= ((f.end() - t).0 as f64 / f.duration.0 as f64).clamp(0.0, 1.0);
        }
        g
    }
}

/// One clip heard in the export.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Sound {
    pub track: usize,
    pub clip: usize,
    pub envelope: Envelope,
}

/// Every clip that is heard, earliest first: audio clips and video clips that play their own sound, not muted, on
/// tracks that aren't muted. A hidden video track is still heard, as on the iPad.
pub fn sounds(project: &Project, timeline: &Timeline) -> Vec<Sound> {
    let mut out = vec![];
    for (ti, track) in project.tracks.iter().enumerate() {
        // Muted, or soloed out (the mixer's rule): not heard.
        if track.muted || project.mix_gain(track) <= 0.0 { continue; }
        let played = timeline.transitions(ti);
        for (ci, clip) in track.clips.iter().enumerate() {
            // A clip at volume 0 can still be heard through its volume keyframes: Envelope::new decides.
            if clip.muted || !clip.enabled { continue; }
            let Some(item) = project.media_item(clip.media_id) else { continue };
            if !matches!(item.kind, MediaKind::Video | MediaKind::Audio) || !project.plays_own_sound(clip) { continue; }
            let into = played.iter().find(|p| p.incoming == ci).map(|p| p.window);
            let out_of = played.iter().find(|p| p.outgoing == ci).map(|p| p.window);
            if let Some(envelope) = Envelope::new(clip, into, out_of) {
                out.push(Sound { track: ti, clip: ci, envelope });
            }
        }
    }
    out.sort_by_key(|s| s.envelope.first);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, Transition};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn project_with(clips: &[(f64, f64)]) -> Project {
        let mut p = Project::new("Test");
        let item = MediaItem { id: Default::default(), name: "v".into(), kind: MediaKind::Video, file_name: "v.mp4".into(),
            duration: s(100.0), width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        let id = item.id;
        p.media.push(item);
        for &(start, len) in clips { p.tracks[0].clips.push(Clip::new(id, s(start), s(len))); }
        p
    }

    /// The captions burned into the video are the track's own clips: at every cue's time the export draws exactly
    /// that caption, nothing between cues, and nothing when captions are switched off (`hiding_captions`).
    #[test]
    fn burned_in_captions_match_the_subtitle_cues() {
        use editor_core::subtitles::{SubtitleFormat, SubtitleOptions};
        let mut p = project_with(&[(0.0, 10.0)]);
        let lines = [("Hello there", 1.0, 2.0), ("Second line", 4.0, 2.5)];
        let heard: Vec<crate::analysis::captions::TimedCaption> = lines.iter()
            .map(|(t, a, d)| crate::analysis::captions::TimedCaption::new(t, TimeRange::new(s(*a), s(*d)))).collect();
        crate::analysis::captions::add_captions(&mut p, &heard, &Default::default()).unwrap();
        let cues = p.subtitle_cues(&SubtitleOptions::default());
        assert_eq!(cues.len(), 2);
        let timeline = Timeline::new(&p);
        let caption_at = |p: &Project, tl: &Timeline, t: Time| -> Vec<String> {
            tl.layers_at(p, t).iter().filter_map(|l| p.tracks[l.track].clips[l.clip].title.as_ref()
                .and_then(|v| v.get("text")).and_then(|v| v.as_str()).map(str::to_string)).collect()
        };
        for cue in &cues {
            let inside = cue.range.start + Time(cue.range.duration.0 / 2);
            assert_eq!(caption_at(&p, &timeline, inside), vec![cue.text.clone()], "{:?}", cue.range);
            assert!(caption_at(&p, &timeline, cue.range.end()).iter().all(|t| *t != cue.text));
        }
        assert!(caption_at(&p, &timeline, s(3.2)).is_empty());
        // Switched off: nothing is drawn, and the files still have the cues.
        let hidden = p.hiding_captions();
        assert!(caption_at(&hidden, &Timeline::new(&hidden), cues[0].range.start).is_empty());
        assert!(p.subtitle_text(SubtitleFormat::Srt, &SubtitleOptions::default()).contains("Hello there"));
    }

    #[test]
    fn frame_and_sample_times() {
        let r = FrameRate::NTSC30;
        assert_eq!(frame_count(Time::ZERO, r), 0);
        assert_eq!(frame_count(r.frame(), r), 1);
        assert_eq!(frame_count(Time(r.frame().0 + 1), r), 2);
        assert_eq!(frame_count(s(10.0), FrameRate::FPS30), 300);
        assert_eq!(to_100ns(s(1.0)), 10_000_000);
        assert_eq!(to_100ns(frame_time(1, r)), 333_667);
        assert_eq!(from_100ns(10_000_000), s(1.0));
        assert_eq!(from_100ns(-25), Time(-1764));
        assert_eq!(sample_index(s(1.0)), 48_000);
        assert_eq!(sample_index(Time(FLICKS_PER_SAMPLE - 1)), 0);
        assert_eq!(sample_to_100ns(48_000), 10_000_000);
        assert_eq!(sample_to_100ns(1), 208);
        // Frames' sound pieces follow each other exactly, even at NTSC rates.
        let total: i64 = (0..30).map(|n| sample_index(frame_time(n + 1, r)) - sample_index(frame_time(n, r))).sum();
        assert_eq!(total, sample_index(frame_time(30, r)));
    }

    #[test]
    fn transition_windows_are_centred_and_on_frames() {
        let mut p = project_with(&[(0.0, 4.0), (4.0, 4.0), (8.0, 1.0)]);
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        let played = played_transitions(&p, 0);
        assert_eq!(played.len(), 1);
        assert_eq!(played[0].window, TimeRange::new(s(3.5), s(1.0)));
        assert_eq!((played[0].outgoing, played[0].incoming), (0, 1));
        // Kept within the shorter clip, and never before the transition before it.
        p.tracks[0].clips[2].transition_in = Some(Transition::new(TransitionKind::WipeLeft, s(3.0)));
        let played = played_transitions(&p, 0);
        assert_eq!(played[1].window, TimeRange::new(s(7.5), s(1.0)));
        // Clips that don't touch have none.
        let mut p = project_with(&[(0.0, 4.0), (5.0, 4.0)]);
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        assert!(played_transitions(&p, 0).is_empty());
    }

    #[test]
    fn transition_never_reaches_back_into_the_one_before() {
        let mut p = project_with(&[(0.0, 4.0), (4.0, 1.0), (5.0, 4.0)]);
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        p.tracks[0].clips[2].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        let played = played_transitions(&p, 0);
        assert_eq!(played.len(), 2);
        assert!(played[1].window.start >= played[0].window.end());
        for w in played.iter().map(|p| p.window) {
            let r = p.settings.frame_rate;
            assert_eq!(r.floor(w.start), w.start);
            assert_eq!(r.floor(w.duration), w.duration);
        }
    }

    #[test]
    fn layers_follow_clips_and_transitions() {
        let mut p = project_with(&[(0.0, 4.0), (4.0, 4.0)]);
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        let v2 = p.add_track(TrackKind::Video);
        let v2 = p.tracks.iter().position(|t| t.id == v2).unwrap();
        let id = p.media[0].id;
        p.tracks[v2].clips.push(Clip::new(id, s(1.0), s(1.0)));
        let tl = Timeline::new(&p);
        let at = |x: f64| tl.layers_at(&p, s(x));
        assert_eq!(at(0.5).len(), 1);
        assert_eq!(at(0.5)[0].clip, 0);
        // The upper track is drawn last.
        assert_eq!(at(1.5).iter().map(|l| l.track).collect::<Vec<_>>(), vec![0, v2]);
        let mid = at(3.6);
        assert_eq!(mid.len(), 2);
        assert_eq!(mid[0].transition.unwrap().role, Role::Outgoing);
        assert_eq!(mid[1].transition.unwrap().role, Role::Incoming);
        assert_eq!(at(4.6).len(), 1);
        assert_eq!(at(4.6)[0].clip, 1);
        assert!(at(8.0).is_empty());
        // A hidden track isn't drawn.
        p.tracks[v2].hidden = true;
        let tl = Timeline::new(&p);
        assert_eq!(tl.layers_at(&p, s(1.5)).len(), 1);
    }

    #[test]
    fn transition_looks() {
        let w = TimeRange::new(s(1.0), s(1.0));
        let tr = |kind, role| LayerTransition { kind, role, window: w, easing: Easing::Linear };
        let d = transition_look(&tr(TransitionKind::CrossDissolve, Role::Incoming), s(1.25));
        assert!((d.strength - 0.25).abs() < 1e-9 && d.shown);
        assert_eq!(transition_look(&tr(TransitionKind::CrossDissolve, Role::Outgoing), s(1.25)).strength, 1.0);
        let out = transition_look(&tr(TransitionKind::DipToBlack, Role::Outgoing), s(1.25));
        assert!(out.shown);
        assert_eq!(out.dip, Some((0.0, 0.5)));
        assert!(!transition_look(&tr(TransitionKind::DipToBlack, Role::Incoming), s(1.25)).shown);
        assert!(transition_look(&tr(TransitionKind::DipToWhite, Role::Incoming), s(1.75)).shown);
        assert_eq!(transition_look(&tr(TransitionKind::DipToWhite, Role::Incoming), s(1.5)).dip, Some((1.0, 1.0)));
        assert_eq!(transition_look(&tr(TransitionKind::WipeLeft, Role::Incoming), s(1.25)).wipe, Some((0.75, 1.0)));
        assert_eq!(transition_look(&tr(TransitionKind::WipeRight, Role::Incoming), s(1.25)).wipe, Some((0.0, 0.25)));
        assert_eq!(transition_look(&tr(TransitionKind::WipeRight, Role::Outgoing), s(1.25)).wipe, None);
        // The newer kinds are drawn on the placed picture, by their eased progress.
        let spin = transition_look(&tr(TransitionKind::Spin, Role::Incoming), s(1.25));
        assert_eq!((spin.moving, spin.shown, spin.strength), (Some(0.25), true, 1.0));
        let eased = LayerTransition { easing: Easing::EaseIn, ..tr(TransitionKind::ZoomIn, Role::Outgoing) };
        assert!(transition_look(&eased, s(1.25)).moving.unwrap() < 0.25);
        assert_eq!(transition_look(&eased, s(3.0)).moving, Some(1.0));
        // Hold is a cut in the middle.
        let hold = LayerTransition { easing: Easing::Hold, ..tr(TransitionKind::CrossDissolve, Role::Incoming) };
        assert_eq!((transition_look(&hold, s(1.4)).strength, transition_look(&hold, s(1.6)).strength), (0.0, 1.0));
    }

    #[test]
    fn fades_and_opacity() {
        let mut c = Clip::new(Default::default(), s(1.0), s(4.0));
        assert_eq!(strength(&c, s(1.0)), 1.0);
        c.opacity = 0.5;
        c.fade_in = s(1.0);
        c.fade_out = s(2.0);
        assert!((strength(&c, s(1.5)) - 0.25).abs() < 1e-9);
        assert!((strength(&c, s(2.5)) - 0.5).abs() < 1e-9);
        assert!((strength(&c, s(4.0)) - 0.25).abs() < 1e-9);
        assert_eq!(strength(&c, s(1.0)), 0.0);
        // Keyframed opacity (in the media's own time) wins over the still value.
        let mut c = Clip::new(Default::default(), s(1.0), s(4.0));
        c.keyframes = serde_json::json!({"opacity": [{"time": 0, "value": 0.0}, {"time": s(2.0).0, "value": 1.0}]});
        assert!((strength(&c, s(2.0)) - 0.5).abs() < 1e-9);
        assert_eq!(strength(&c, s(4.0)), 1.0);
    }

    fn close(a: (f64, f64), b: (f64, f64)) -> bool { (a.0 - b.0).abs() < 1e-6 && (a.1 - b.1).abs() < 1e-6 }

    #[test]
    fn fit_modes() {
        let frame = (1920.0, 1080.0);
        let mut t = ClipTransform::default();
        // A square picture fits by height, centred: letterboxed at the sides.
        let m = placement((1000.0, 1000.0), frame, &t, 0.0);
        assert!(close(m.apply(0.0, 0.0), (420.0, 0.0)));
        assert!(close(m.apply(1000.0, 1000.0), (1500.0, 1080.0)));
        t.fit = FitMode::Fill;
        let m = placement((1000.0, 1000.0), frame, &t, 0.0);
        assert!(close(m.apply(0.0, 0.0), (0.0, -420.0)));
        t.fit = FitMode::Stretch;
        let m = placement((1000.0, 1000.0), frame, &t, 0.0);
        assert!(close(m.apply(1000.0, 1000.0), frame));
        // Original: half the project's width stays half the frame's width.
        t.fit = FitMode::Original;
        let m = placement((960.0, 540.0), frame, &t, 0.5);
        assert!(close(m.apply(0.0, 0.0), (480.0, 270.0)));
        // Unknown original size: as Fit.
        let m = placement((960.0, 540.0), frame, &t, 0.0);
        assert!(close(m.apply(0.0, 0.0), (0.0, 0.0)));
    }

    #[test]
    fn position_scale_and_turn() {
        let frame = (1920.0, 1080.0);
        let t = ClipTransform { x: 0.25, y: -0.25, scale: 0.5, rotation: 0.0, fit: FitMode::Fit };
        let m = placement(frame, frame, &t, 0.0);
        // Its centre moves a quarter of the frame right and up.
        assert!(close(m.apply(960.0, 540.0), (1440.0, 270.0)));
        assert!(close(m.apply(0.0, 0.0), (960.0, 0.0)));
        // A quarter turn clockwise puts the picture's top-left corner at the top right.
        let t = ClipTransform { rotation: 90.0, ..ClipTransform::default() };
        let m = placement((100.0, 100.0), (100.0, 100.0), &t, 0.0);
        assert!(close(m.apply(0.0, 0.0), (100.0, 0.0)));
        let inv = m.inverse().unwrap();
        assert!(close(inv.apply(100.0, 0.0), (0.0, 0.0)));
        assert!(close(m.scales(), (1.0, 1.0)));
        assert!(Affine { a: 0.0, b: 0.0, c: 0.0, d: 0.0, tx: 0.0, ty: 0.0 }.inverse().is_none());
    }

    #[test]
    fn loudness_with_fades_and_transitions() {
        let mut c = Clip::new(Default::default(), s(2.0), s(4.0));
        c.volume = 0.5;
        let e = Envelope::new(&c, None, None).unwrap();
        assert_eq!((e.first, e.last), (s(2.0), s(6.0)));
        assert_eq!(e.gain(s(3.0)), 0.5);
        assert_eq!(e.gain(s(7.0)), 0.0);
        c.fade_in = s(1.0);
        c.fade_out = s(1.0);
        let e = Envelope::new(&c, None, None).unwrap();
        assert!((e.gain(s(2.5)) - 0.25).abs() < 1e-9);
        assert!((e.gain(s(5.5)) - 0.25).abs() < 1e-9);
        // Transitions replace the fades and reach past the clip's edges.
        let e = Envelope::new(&c, Some(TimeRange::new(s(1.5), s(1.0))), Some(TimeRange::new(s(5.5), s(1.0)))).unwrap();
        assert_eq!((e.first, e.last), (s(1.5), s(6.5)));
        assert!((e.gain(s(2.0)) - 0.25).abs() < 1e-9);
        assert!((e.gain(s(6.0)) - 0.25).abs() < 1e-9);
        // A fall that would start before the rise ends starts where it ends.
        let mut short = Clip::new(Default::default(), s(0.0), s(1.0));
        short.fade_in = s(0.8);
        short.fade_out = s(0.8);
        let e = Envelope::new(&short, None, None).unwrap();
        assert!((e.gain(s(0.8)) - 1.0).abs() < 1e-9);
        assert!((e.gain(s(0.9)) - 0.5).abs() < 1e-9);
        short.volume = 0.0;
        assert!(Envelope::new(&short, None, None).is_none());
    }

    #[test]
    fn who_is_heard() {
        let mut p = project_with(&[(0.0, 4.0), (4.0, 4.0), (8.0, 2.0)]);
        p.tracks[0].clips[1].muted = true;
        p.tracks[0].clips[2].volume = 0.0;
        let tl = Timeline::new(&p);
        let heard = sounds(&p, &tl);
        assert_eq!(heard.len(), 1);
        assert_eq!(heard[0].clip, 0);
        p.tracks[0].muted = true;
        assert!(sounds(&p, &Timeline::new(&p)).is_empty());
        // A video without sound isn't heard.
        p.tracks[0].muted = false;
        p.media[0].has_audio = false;
        assert!(sounds(&p, &Timeline::new(&p)).is_empty());
    }

    #[test]
    fn volume_keyframes_and_solo_decide_who_is_heard() {
        let mut p = project_with(&[(0.0, 4.0), (4.0, 4.0)]);
        // At volume 0, but turned up by its keyframes: heard. Keyframes all at 0: not heard.
        p.tracks[0].clips[0].volume = 0.0;
        p.tracks[0].clips[0].keyframes["volume"] = serde_json::json!([{"time": 0, "value": 0.0}, {"time": 1, "value": 0.8}]);
        p.tracks[0].clips[1].keyframes["volume"] = serde_json::json!([{"time": 0, "value": 0.0}]);
        let heard = sounds(&p, &Timeline::new(&p));
        assert_eq!(heard.iter().map(|h| h.clip).collect::<Vec<_>>(), vec![0]);
        assert_eq!(heard[0].envelope.volume, 0.0);
        // Another track soloed: this one is soloed out.
        let mut other = p.tracks[0].clone();
        other.id = Default::default();
        other.clips.clear();
        other.solo = true;
        p.tracks.push(other);
        assert!(sounds(&p, &Timeline::new(&p)).is_empty());
        p.tracks[0].solo = true;
        assert_eq!(sounds(&p, &Timeline::new(&p)).len(), 1);
        // A fader at 0 (or the master) silences it too.
        p.tracks[0].volume = 0.0;
        assert!(sounds(&p, &Timeline::new(&p)).is_empty());
    }
}
