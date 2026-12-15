//! A clip's colour, as in Core/Sources/EditorCore: the basic correction (`ColorAdjustment` in Looks.swift), the
//! creative look and the Lumetri-style grade (ColorGrade.swift), and their edits (ColorEdits.swift). A clip keeps its
//! colour as the JSON Swift writes (`Clip::color`); these types read and write it in that very shape, and keep
//! every value in range as Swift does. Drawing with them is the picture renderer's business.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, keyframe_value, Keyframe, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

fn c(v: f64, low: f64, high: f64, normal: f64) -> f64 { if v.is_finite() { clamp(v, low, high) } else { normal } }

// MARK: Colour wheels and curves

/// One colour wheel (lift, gamma or gain): a push of each channel and of all three together, each −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ColorWheel { pub red: f64, pub green: f64, pub blue: f64, pub luma: f64 }

impl ColorWheel {
    pub const NEUTRAL: ColorWheel = ColorWheel { red: 0.0, green: 0.0, blue: 0.0, luma: 0.0 };
    pub fn is_neutral(&self) -> bool { *self == ColorWheel::NEUTRAL }
    pub fn clamped(self) -> ColorWheel {
        let w = |v: f64| c(v, -1.0, 1.0, 0.0);
        ColorWheel { red: w(self.red), green: w(self.green), blue: w(self.blue), luma: w(self.luma) }
    }
}

/// A point of a curve, both 0…1.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct CurvePoint { pub x: f64, pub y: f64 }

pub const MAX_CURVE_POINTS: usize = 16;

/// Sorted, inside 0…1 (y inside `y_range`), finite, at most `MAX_CURVE_POINTS`; points at the same x keep the last.
fn tidy(points: &[CurvePoint], y_low: f64, y_high: f64, x_below_one: bool) -> Vec<CurvePoint> {
    let mut kept: Vec<(usize, CurvePoint)> = vec![];
    for p in points.iter().filter(|p| p.x.is_finite() && p.y.is_finite()) {
        let mut x = clamp(p.x, 0.0, 1.0);
        if x_below_one && x >= 1.0 { x = 0.0; }
        kept.push((kept.len(), CurvePoint { x, y: clamp(p.y, y_low, y_high) }));
    }
    // Of two points at the same x the later one in the list wins.
    kept.sort_by(|a, b| a.1.x.partial_cmp(&b.1.x).unwrap().then(a.0.cmp(&b.0)));
    let mut out: Vec<CurvePoint> = vec![];
    for (_, point) in kept {
        match out.last_mut() {
            Some(last) if last.x == point.x => *last = point,
            _ => out.push(point),
        }
    }
    out.truncate(MAX_CURVE_POINTS);
    out
}

/// A tone curve through control points: input 0…1 across, output 0…1 up. With no points (or only the two corners)
/// it changes nothing.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ToneCurve { pub points: Vec<CurvePoint> }

impl ToneCurve {
    pub fn is_identity(&self) -> bool {
        self.points.is_empty() || self.points == [CurvePoint { x: 0.0, y: 0.0 }, CurvePoint { x: 1.0, y: 1.0 }]
    }
    pub fn clamped(&self) -> ToneCurve { ToneCurve { points: tidy(&self.points, 0.0, 1.0, false) } }
}

/// Hue vs saturation: x the hue in turns (0…1, wrapping round), y the saturation's multiplier 0…2.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct HueCurve { pub points: Vec<CurvePoint> }

impl HueCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.y == 1.0) }
    pub fn clamped(&self) -> HueCurve {
        // Points at x = 1 are the same hue as x = 0.
        let wrapped: Vec<CurvePoint> = self.points.iter().map(|p| CurvePoint { x: if p.x == 1.0 { 0.0 } else { p.x }, y: p.y }).collect();
        HueCurve { points: tidy(&wrapped, 0.0, 2.0, true) }
    }
}

/// The curves section: a luma curve, one curve per channel and hue vs saturation.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ColorCurves {
    pub luma: ToneCurve,
    pub red: ToneCurve,
    pub green: ToneCurve,
    pub blue: ToneCurve,
    pub hue_vs_saturation: HueCurve,
}

impl ColorCurves {
    pub fn is_identity(&self) -> bool {
        self.luma.is_identity() && self.red.is_identity() && self.green.is_identity() && self.blue.is_identity()
            && self.hue_vs_saturation.is_identity()
    }
    pub fn clamped(&self) -> ColorCurves {
        ColorCurves { luma: self.luma.clamped(), red: self.red.clamped(), green: self.green.clamped(), blue: self.blue.clamped(),
                      hue_vs_saturation: self.hue_vs_saturation.clamped() }
    }
}

/// A colour range picked by hue, saturation and luma, with soft edges, and a change made only inside it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HslSecondary {
    /// The picked hue's centre, degrees.
    pub hue: f64,
    pub hue_range: f64,
    pub hue_softness: f64,
    pub saturation_low: f64,
    pub saturation_high: f64,
    pub saturation_softness: f64,
    pub luma_low: f64,
    pub luma_high: f64,
    pub luma_softness: f64,
    pub invert: bool,
    /// Turns hues inside the range, degrees −180…180.
    pub hue_shift: f64,
    /// Multiplies saturation inside the range, 0…2.
    pub saturation: f64,
    /// Added to the brightness inside the range, −1…1.
    pub brightness: f64,
    /// Shows the picked range (in colour, the rest grey) instead of the change.
    pub show_mask: bool,
}

impl Default for HslSecondary {
    fn default() -> Self {
        HslSecondary { hue: 30.0, hue_range: 25.0, hue_softness: 20.0, saturation_low: 0.1, saturation_high: 1.0,
            saturation_softness: 0.1, luma_low: 0.0, luma_high: 1.0, luma_softness: 0.1, invert: false, hue_shift: 0.0,
            saturation: 1.0, brightness: 0.0, show_mask: false }
    }
}

impl HslSecondary {
    pub fn is_identity(&self) -> bool { !self.show_mask && self.hue_shift == 0.0 && self.saturation == 1.0 && self.brightness == 0.0 }
    pub fn clamped(&self) -> HslSecondary {
        let mut s = *self;
        s.hue = if self.hue.is_finite() { self.hue - 360.0 * (self.hue / 360.0).floor() } else { 30.0 };
        s.hue_range = c(self.hue_range, 0.0, 180.0, 25.0);
        s.hue_softness = c(self.hue_softness, 0.0, 180.0, 20.0);
        s.saturation_low = c(self.saturation_low, 0.0, 1.0, 0.0);
        s.saturation_high = c(self.saturation_high, 0.0, 1.0, 1.0);
        s.saturation_softness = c(self.saturation_softness, 0.0, 1.0, 0.1);
        s.luma_low = c(self.luma_low, 0.0, 1.0, 0.0);
        s.luma_high = c(self.luma_high, 0.0, 1.0, 1.0);
        s.luma_softness = c(self.luma_softness, 0.0, 1.0, 0.1);
        if s.saturation_low > s.saturation_high { std::mem::swap(&mut s.saturation_low, &mut s.saturation_high); }
        if s.luma_low > s.luma_high { std::mem::swap(&mut s.luma_low, &mut s.luma_high); }
        s.hue_shift = c(self.hue_shift, -180.0, 180.0, 0.0);
        s.saturation = c(self.saturation, 0.0, 2.0, 1.0);
        s.brightness = c(self.brightness, -1.0, 1.0, 0.0);
        s
    }
}

/// The colour of a picture in Lab: each channel's mean and standard deviation.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct LabStats { pub mean: [f64; 3], pub deviation: [f64; 3] }

/// "Match to": moves this clip's colour statistics onto a reference frame's.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorMatch {
    pub source: LabStats,
    pub target: LabStats,
    /// 0 (no change) … 1 (full match).
    pub strength: f64,
    /// Matches the lightness too (else only colour).
    pub matches_lightness: bool,
}

impl ColorMatch {
    pub fn clamped(&self) -> ColorMatch {
        let mut m = *self;
        m.strength = c(self.strength, 0.0, 1.0, 1.0);
        m
    }
}

/// Everything Lumetri-style a clip has on top of its basic correction and creative look.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ColorGrade {
    #[serde(rename = "match", skip_serializing_if = "Option::is_none")]
    pub color_match: Option<ColorMatch>,
    pub curves: ColorCurves,
    /// Shadows.
    pub lift: ColorWheel,
    /// Midtones.
    pub gamma: ColorWheel,
    /// Highlights.
    pub gain: ColorWheel,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secondary: Option<HslSecondary>,
}

impl ColorGrade {
    /// Changes nothing (how Swift decides to leave it out of the file is `==` the default: see `ColorAdjustment`).
    pub fn is_identity(&self) -> bool {
        self.color_match.is_none() && self.curves.is_identity() && self.wheels_are_neutral()
            && self.secondary.map_or(true, |s| s.is_identity())
    }
    pub fn wheels_are_neutral(&self) -> bool { self.lift.is_neutral() && self.gamma.is_neutral() && self.gain.is_neutral() }
    pub fn clamped(&self) -> ColorGrade {
        ColorGrade { color_match: self.color_match.map(|m| m.clamped()), curves: self.curves.clamped(), lift: self.lift.clamped(),
                     gamma: self.gamma.clamped(), gain: self.gain.clamped(), secondary: self.secondary.map(|s| s.clamped()) }
    }
}

// MARK: The creative look

fn d_intensity() -> f64 { 1.0 }

/// A creative look (`.cube` file or a built-in look) on a clip, by id.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LutReference {
    /// A built-in look's `"builtin.<name>"`, or an imported table's id.
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// How much of the look is mixed in, 0…1.
    #[serde(default = "d_intensity")]
    pub intensity: f64,
    /// Animation of the intensity, in the clip's source time; empty: not animated.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub intensity_keyframes: Vec<Keyframe>,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl LutReference {
    pub fn new(id: &str, name: &str, intensity: f64) -> LutReference {
        LutReference { id: id.into(), name: name.into(), intensity, intensity_keyframes: vec![], extra: Map::new() }
    }
    /// The intensity at a source time (animated when it has keyframes).
    pub fn intensity_at(&self, source: Time) -> f64 { clamp(keyframe_value(&self.intensity_keyframes, source, self.intensity), 0.0, 1.0) }
    pub fn clamped(&self) -> LutReference {
        let mut r = self.clone();
        r.intensity = c(self.intensity, 0.0, 1.0, 1.0);
        let mut keys: Vec<Keyframe> = self.intensity_keyframes.iter().filter(|k| k.value.is_finite())
            .map(|k| Keyframe { time: k.time, value: clamp(k.value, 0.0, 1.0), easing: k.easing.normalized() }).collect();
        // Stable, as Swift's sort keeps equal times in order here (they are then merged, the last one kept).
        keys.sort_by_key(|k| k.time);
        let mut unique: Vec<Keyframe> = vec![];
        for k in keys {
            match unique.last_mut() {
                Some(last) if last.time == k.time => *last = k,
                _ => unique.push(k),
            }
        }
        r.intensity_keyframes = unique;
        r
    }
}

// MARK: The basic correction

fn zero() -> f64 { 0.0 }
fn one() -> f64 { 1.0 }

/// A clip's colour correction. The identity changes nothing.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ColorAdjustment {
    /// Stops of light, −3…3.
    #[serde(default = "zero")]
    pub exposure: f64,
    /// 0…2, 1 unchanged.
    #[serde(default = "one")]
    pub contrast: f64,
    /// 0 (grey)…2, 1 unchanged.
    #[serde(default = "one")]
    pub saturation: f64,
    /// −1 (cooler)…1 (warmer).
    #[serde(default = "zero")]
    pub temperature: f64,
    /// −1 (greener)…1 (more magenta).
    #[serde(default = "zero")]
    pub tint: f64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub lut: Option<LutReference>,
    // Written only when it isn't the default, as Swift does.
    #[serde(skip_serializing_if = "is_default_grade", default)]
    pub grade: ColorGrade,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

fn is_default_grade(g: &ColorGrade) -> bool { *g == ColorGrade::default() }

impl Default for ColorAdjustment {
    fn default() -> Self {
        ColorAdjustment { exposure: 0.0, contrast: 1.0, saturation: 1.0, temperature: 0.0, tint: 0.0, lut: None,
                          grade: ColorGrade::default(), extra: Map::new() }
    }
}

impl ColorAdjustment {
    pub fn identity() -> ColorAdjustment { ColorAdjustment::default() }
    pub fn is_identity(&self) -> bool { *self == ColorAdjustment::default() }
    /// Only the basic correction (exposure … tint) is set.
    pub fn is_basic_only(&self) -> bool { self.lut.is_none() && self.grade.is_identity() }
    pub fn clamped(&self) -> ColorAdjustment {
        ColorAdjustment {
            exposure: c(self.exposure, -3.0, 3.0, 0.0), contrast: c(self.contrast, 0.0, 2.0, 1.0),
            saturation: c(self.saturation, 0.0, 2.0, 1.0), temperature: c(self.temperature, -1.0, 1.0, 0.0),
            tint: c(self.tint, -1.0, 1.0, 0.0), lut: self.lut.as_ref().map(|l| l.clamped()), grade: self.grade.clamped(),
            extra: self.extra.clone(),
        }
    }
    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("a colour always encodes") }
}

/// What "Auto" found: exposure to add, and the gain and lift that make the brightest and darkest areas neutral.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AutoColorResult { pub exposure: f64, pub gain: ColorWheel, pub lift: ColorWheel }

impl Clip {
    /// The clip's colour (the identity when it can't be read).
    pub fn color_adjustment(&self) -> ColorAdjustment { serde_json::from_value(self.color.clone()).unwrap_or_default() }
    pub fn set_color_adjustment(&mut self, color: &ColorAdjustment) { self.color = color.to_value(); }
}

// MARK: Edits

impl Project {
    fn change_color<T>(&mut self, clip_id: Id, change: impl FnOnce(&Project, &Clip, &mut ColorAdjustment) -> EditResult<T>) -> EditResult<T> {
        let (t, c) = self.unlocked(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let before = clip.color_adjustment();
        let mut color = before.clone();
        let out = change(self, &clip, &mut color)?;
        // Written back only when it changed, so a change to nothing is no undo step (as in Swift).
        if color != before { self.tracks[t].clips[c].set_color_adjustment(&color); }
        Ok(out)
    }

    /// Gives a clip a creative look (None takes it away). Its intensity is the reference's, 0…1.
    pub fn set_lut(&mut self, lut: Option<&LutReference>, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| {
            if lut.is_some_and(|l| l.id.is_empty() || !l.intensity.is_finite()) { return Err(EditError::OutOfRange); }
            color.lut = lut.map(|l| l.clamped());
            Ok(())
        })
    }

    /// Sets the look's intensity. Without keyframes it sets the value; with keyframes it sets (adds or replaces)
    /// the keyframe at `time` (a timeline time inside the clip).
    pub fn set_lut_intensity(&mut self, value: f64, clip_id: Id, time: Option<Time>) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let Some(lut) = color.lut.as_mut().filter(|_| value.is_finite()) else { return Err(EditError::OutOfRange) };
            let v = clamp(value, 0.0, 1.0);
            if lut.intensity_keyframes.is_empty() {
                lut.intensity = v;
            } else {
                let time = time.ok_or(EditError::OutOfRange)?;
                lut.intensity_keyframes.set_key(project.keyframe_time(clip, time)?, v, None, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Turns animation of the look's intensity on (a first keyframe at `time` with its value now) or off (it keeps
    /// the value it has at `time`).
    pub fn set_lut_intensity_keyframing(&mut self, on: bool, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let Some(lut) = color.lut.as_mut() else { return Err(EditError::OutOfRange) };
            if on == !lut.intensity_keyframes.is_empty() { return Ok(()); }
            if on {
                lut.intensity_keyframes = vec![Keyframe::new(project.keyframe_time(clip, time)?, lut.intensity, Easing::Linear)];
            } else {
                let at = project.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
                lut.intensity = lut.intensity_at(clip.source_time(at));
                lut.intensity_keyframes.clear();
            }
            Ok(())
        })
    }

    /// Changes how the look's intensity goes on from its keyframe at a timeline time, keeping its value. Nothing
    /// happens when there is no keyframe there (or no look).
    pub fn set_lut_intensity_keyframe_easing(&mut self, easing: Easing, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if let Some(lut) = color.lut.as_mut() {
                let at = clip.source_time(project.settings.frame_rate.snap(time));
                lut.intensity_keyframes.set_key_easing(easing, at, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Removes the look's intensity keyframe at a timeline time (if there is one there).
    pub fn remove_lut_intensity_keyframe(&mut self, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if let Some(lut) = color.lut.as_mut() {
                let at = clip.source_time(project.settings.frame_rate.snap(time));
                lut.intensity_keyframes.remove_key(at, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Replaces a clip's grade (kept in range).
    pub fn set_grade(&mut self, grade: &ColorGrade, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| { color.grade = grade.clamped(); Ok(()) })
    }

    /// Applies what "Auto" found: exposure is set, the gain and lift wheels' colour (not their luma) are replaced.
    pub fn apply_auto_color(&mut self, result: &AutoColorResult, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| {
            color.exposure = result.exposure;
            color.grade.gain = ColorWheel { luma: color.grade.gain.luma, ..result.gain };
            color.grade.lift = ColorWheel { luma: color.grade.lift.luma, ..result.lift };
            *color = color.clamped();
            Ok(())
        })
    }

    /// Sets (or with None removes) a clip's colour match.
    pub fn set_color_match(&mut self, color_match: Option<&ColorMatch>, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| { color.grade.color_match = color_match.map(|m| m.clamped()); Ok(()) })
    }

    /// The clips that use a look, by its id (to warn before an imported table is deleted).
    pub fn clips_using_lut(&self, id: &str) -> Vec<Id> {
        self.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.color_adjustment().lut.is_some_and(|l| l.id == id)).map(|c| c.id).collect()
    }
}
