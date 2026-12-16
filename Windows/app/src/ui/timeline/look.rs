//! How the timeline looks, as chosen in View > Timeline: the pictures on video clips, how a waveform is drawn, how
//! tall the tracks are, and what a clip shows (its name, its media's label colour, an "fx" badge). Kept in the preferences, so it is the same in every project and the next time.

use serde::{Deserialize, Serialize};

/// The pictures a video clip shows under its name.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ClipPictures {
    /// Just the colour and the name (the lightest to draw).
    None,
    /// The first frame, once, at the clip's left end.
    First,
    /// A strip of frames along the whole clip.
    #[default]
    Filmstrip,
}

/// How a sound clip's waveform is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WaveStyle {
    /// Peaks above and below the middle line.
    #[default]
    Standard,
    /// Only how loud: bars rising from the bottom edge.
    Rectified,
    /// Loudness in decibels (60 dB shown), so quiet passages show up beside loud ones.
    Logarithmic,
}

/// Preset track heights.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TrackSize { Small, #[default] Medium, Large }

impl TrackSize {
    /// What a track's usual height is multiplied by.
    pub fn scale(self) -> f32 { match self { TrackSize::Small => 0.7, TrackSize::Medium => 1.0, TrackSize::Large => 1.6 } }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct TimelineLook {
    pub pictures: ClipPictures,
    pub wave: WaveStyle,
    pub size: TrackSize,
    /// The clip's name (and speed) along its top.
    pub names: bool,
    /// A clip takes its media's label colour (Project panel) instead of its kind's.
    pub label_colours: bool,
    /// A small "fx" badge on clips with effects, a grade, masks or sound effects.
    pub badges: bool,
}

impl Default for TimelineLook {
    fn default() -> Self {
        TimelineLook { pictures: ClipPictures::default(), wave: WaveStyle::default(), size: TrackSize::default(), names: true, label_colours: true, badges: true }
    }
}

/// One choice in the View > Timeline menu.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LookChange { Pictures(ClipPictures), Wave(WaveStyle), Size(TrackSize), Names(bool), LabelColours(bool), Badges(bool) }

impl TimelineLook {
    pub fn with(mut self, change: LookChange) -> TimelineLook {
        match change {
            LookChange::Pictures(p) => self.pictures = p,
            LookChange::Wave(w) => self.wave = w,
            LookChange::Size(s) => self.size = s,
            LookChange::Names(on) => self.names = on,
            LookChange::LabelColours(on) => self.label_colours = on,
            LookChange::Badges(on) => self.badges = on,
        }
        self
    }
}

impl ClipPictures {
    pub const ALL: [ClipPictures; 3] = [ClipPictures::None, ClipPictures::First, ClipPictures::Filmstrip];
    pub fn title(self) -> &'static str {
        match self { ClipPictures::None => "None", ClipPictures::First => "First frame", ClipPictures::Filmstrip => "Filmstrip" }
    }
}

impl WaveStyle {
    pub const ALL: [WaveStyle; 3] = [WaveStyle::Standard, WaveStyle::Rectified, WaveStyle::Logarithmic];
    pub fn title(self) -> &'static str {
        match self { WaveStyle::Standard => "Standard", WaveStyle::Rectified => "Rectified", WaveStyle::Logarithmic => "Logarithmic" }
    }

    /// How tall a peak of `level` (0 silent, 1 full scale; louder allowed) is drawn, as a share of the room.
    pub fn height(self, level: f32) -> f32 {
        let level = if level.is_finite() { level.max(0.0) } else { 0.0 };
        match self {
            WaveStyle::Standard | WaveStyle::Rectified => level,
            WaveStyle::Logarithmic => ((20.0 * level.max(1e-6).log10() + 60.0) / 60.0).clamp(0.0, 1.0),
        }
    }
}

impl TrackSize {
    pub const ALL: [TrackSize; 3] = [TrackSize::Small, TrackSize::Medium, TrackSize::Large];
    pub fn title(self) -> &'static str {
        match self { TrackSize::Small => "Small", TrackSize::Medium => "Medium", TrackSize::Large => "Large" }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_look_is_todays() {
        let l = TimelineLook::default();
        assert_eq!((l.pictures, l.wave, l.size), (ClipPictures::Filmstrip, WaveStyle::Standard, TrackSize::Medium));
        assert_eq!(TrackSize::Medium.scale(), 1.0);
        assert!(l.names && l.label_colours && l.badges);
    }

    #[test]
    fn clip_display_options_switch_off_one_at_a_time_and_older_files_show_everything() {
        let l = TimelineLook::default().with(LookChange::Names(false)).with(LookChange::Badges(false));
        assert!(!l.names && l.label_colours && !l.badges);
        let back: TimelineLook = serde_json::from_str(&serde_json::to_string(&l).unwrap()).unwrap();
        assert_eq!(back, l);
        let old: TimelineLook = serde_json::from_str(r#"{"pictures":"none","wave":"standard","size":"small"}"#).unwrap();
        assert!(old.names && old.label_colours && old.badges);
    }

    #[test]
    fn a_choice_changes_only_its_own_part() {
        let l = TimelineLook::default().with(LookChange::Wave(WaveStyle::Logarithmic)).with(LookChange::Size(TrackSize::Large));
        assert_eq!((l.pictures, l.wave, l.size), (ClipPictures::Filmstrip, WaveStyle::Logarithmic, TrackSize::Large));
    }

    #[test]
    fn a_missing_or_unknown_field_in_the_file_keeps_the_default() {
        let l: TimelineLook = serde_json::from_str(r#"{"wave":"rectified"}"#).unwrap();
        assert_eq!((l.pictures, l.wave, l.size), (ClipPictures::Filmstrip, WaveStyle::Rectified, TrackSize::Medium));
        assert_eq!(serde_json::from_str::<TimelineLook>(&serde_json::to_string(&l).unwrap()).unwrap(), l);
    }

    #[test]
    fn logarithmic_waves_lift_quiet_sound() {
        assert_eq!(WaveStyle::Standard.height(0.5), 0.5);
        assert_eq!(WaveStyle::Logarithmic.height(1.0), 1.0);
        assert_eq!(WaveStyle::Logarithmic.height(0.0), 0.0);
        // -20 dB is a tenth of full scale, and two thirds of the way up the 60 dB shown.
        assert!((WaveStyle::Logarithmic.height(0.1) - 2.0 / 3.0).abs() < 1e-4);
        assert!(WaveStyle::Logarithmic.height(0.01) > WaveStyle::Standard.height(0.01) * 10.0);
        assert_eq!(WaveStyle::Logarithmic.height(f32::NAN), 0.0);
        assert_eq!(WaveStyle::Logarithmic.height(4.0), 1.0);
    }
}
