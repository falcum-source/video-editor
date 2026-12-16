//! A clip's sound as the iPad makes it: its loudness over time (volume, volume keyframes, fades, transitions) and
//! its audio effects (Core/Sources/EditorCore/AudioEffects.swift, run as App/Sources/Engine/Audio does). Read from
//! the project's JSON here, so the model crate needn't know the effects. Used by playback (media/windows/sound.rs)
//! and by export (export/sound.rs), so both sound the same.
//!
//! As on the iPad, the effects come after the clip's volume (they hear the sound as loud as it is in the mix), and
//! they only run while the clip sounds: an echo or reverb tail stops at the clip's end.

mod dsp;
pub mod keyframes;
mod loudness;
pub mod meter;
pub mod moods;
pub mod repair;
pub mod voice;

pub use keyframes::Animatable;
pub use loudness::{Loudness, VolumeCurve};
pub use meter::{LoudnessMeter, LoudnessReport, LoudnessTarget, TruePeakLimiter};
pub use repair::NoiseProfile;

use dsp::{Biquad, Coefficients, Compressor, Delay, NoiseGate, PitchShifter, Reverb, Shape};
use repair::{DeEsser, DeHummer, SpectralDenoiser};
use editor_core::{Clip, Time};
use serde_json::Value;

/// The kinds of effect on a clip's sound, as saved (`AudioEffectKind`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AudioEffectKind {
    Equalizer, HighPass, LowPass, Compressor, NoiseGate, Reverb, Delay, Pitch, VoiceEnhance,
    /// Noise reduction, de-esser and hum removal (repair.rs).
    Denoise, DeEss, DeHum,
    /// A peak limiter with no look-ahead (`PeakLimiter`).
    Limiter,
    /// A sound mood ("Behind a wall", "Underwater"…, moods.rs) and Enhance voice (voice.rs).
    Mood, EnhanceVoice,
    /// Stereo width: the side (left minus right) times `width`, the mid kept (mid/side).
    StereoWidth,
}

/// One setting of an effect: its key as saved, its range and its default.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Parameter { pub key: &'static str, pub min: f64, pub max: f64, pub default: f64 }

/// A filter's resonance when flat, as Swift saves it (not exactly 1/√2).
#[allow(clippy::approx_constant)]
const Q_FLAT: f64 = 0.7071;

const fn p(key: &'static str, min: f64, max: f64, default: f64) -> Parameter { Parameter { key, min, max, default } }

impl AudioEffectKind {
    pub const ALL: [AudioEffectKind; 16] = [
        AudioEffectKind::Equalizer, AudioEffectKind::HighPass, AudioEffectKind::LowPass, AudioEffectKind::Compressor,
        AudioEffectKind::NoiseGate, AudioEffectKind::Reverb, AudioEffectKind::Delay, AudioEffectKind::Pitch,
        AudioEffectKind::VoiceEnhance, AudioEffectKind::Denoise, AudioEffectKind::DeEss, AudioEffectKind::DeHum,
        AudioEffectKind::Limiter, AudioEffectKind::Mood, AudioEffectKind::EnhanceVoice, AudioEffectKind::StereoWidth,
    ];

    /// The name it is saved under.
    pub fn name(self) -> &'static str {
        match self {
            AudioEffectKind::Equalizer => "equalizer",
            AudioEffectKind::HighPass => "highPass",
            AudioEffectKind::LowPass => "lowPass",
            AudioEffectKind::Compressor => "compressor",
            AudioEffectKind::NoiseGate => "noiseGate",
            AudioEffectKind::Reverb => "reverb",
            AudioEffectKind::Delay => "delay",
            AudioEffectKind::Pitch => "pitch",
            AudioEffectKind::VoiceEnhance => "voiceEnhance",
            AudioEffectKind::Denoise => "denoise",
            AudioEffectKind::DeEss => "deEss",
            AudioEffectKind::DeHum => "deHum",
            AudioEffectKind::Limiter => "limiter",
            AudioEffectKind::Mood => "mood",
            AudioEffectKind::EnhanceVoice => "enhanceVoice",
            AudioEffectKind::StereoWidth => "stereoWidth",
        }
    }

    pub fn from_name(name: &str) -> Option<AudioEffectKind> {
        Self::ALL.into_iter().find(|k| k.name() == name)
    }

    /// The settings, in the iPad's order (units: dB, Hz, ms, semitones, or a plain number).
    pub fn parameters(self) -> &'static [Parameter] {
        match self {
            // Low shelf at 120 Hz, a bell at `midFrequency`, high shelf at 8 kHz.
            AudioEffectKind::Equalizer => { const P: &[Parameter] = &[p("low", -24.0, 24.0, 0.0), p("mid", -24.0, 24.0, 0.0),
                                            p("midFrequency", 200.0, 5000.0, 1000.0), p("high", -24.0, 24.0, 0.0)]; P }
            // Resonance is the filter's Q: 0.7071 flat (Swift's exact number), higher rings at the cutoff.
            AudioEffectKind::HighPass => { const P: &[Parameter] = &[p("frequency", 20.0, 2000.0, 80.0), p("resonance", 0.5, 10.0, Q_FLAT)]; P }
            AudioEffectKind::LowPass => { const P: &[Parameter] = &[p("frequency", 50.0, 20000.0, 8000.0), p("resonance", 0.5, 10.0, Q_FLAT)]; P }
            AudioEffectKind::Compressor => { const P: &[Parameter] = &[p("threshold", -60.0, 0.0, -18.0), p("ratio", 1.0, 20.0, 4.0),
                                             p("attack", 0.1, 200.0, 10.0), p("release", 10.0, 2000.0, 150.0),
                                             p("makeup", 0.0, 24.0, 0.0)]; P }
            AudioEffectKind::NoiseGate => { const P: &[Parameter] = &[p("threshold", -90.0, 0.0, -50.0)]; P }
            AudioEffectKind::Reverb => { const P: &[Parameter] = &[p("mix", 0.0, 1.0, 0.3), p("size", 0.0, 1.0, 0.5)]; P }
            AudioEffectKind::Delay => { const P: &[Parameter] = &[p("time", 1.0, 2000.0, 250.0), p("feedback", 0.0, 0.95, 0.35),
                                        p("mix", 0.0, 1.0, 0.3)]; P }
            AudioEffectKind::Pitch => { const P: &[Parameter] = &[p("semitones", -12.0, 12.0, 0.0)]; P }
            AudioEffectKind::VoiceEnhance => { const P: &[Parameter] = &[p("amount", 0.0, 1.0, 0.5)]; P }
            // How far the noise comes down: 0 nothing, 1 up to 30 dB.
            AudioEffectKind::Denoise => { const P: &[Parameter] = &[p("amount", 0.0, 1.0, 0.6)]; P }
            AudioEffectKind::DeEss => { const P: &[Parameter] = &[p("frequency", 2000.0, 12000.0, 6000.0), p("threshold", -60.0, 0.0, -30.0),
                                        p("range", 0.0, 24.0, 8.0)]; P }
            AudioEffectKind::DeHum => { const P: &[Parameter] = &[p("frequency", 45.0, 65.0, 50.0), p("harmonics", 1.0, 8.0, 4.0),
                                        p("amount", 0.0, 1.0, 1.0)]; P }
            AudioEffectKind::Limiter => { const P: &[Parameter] = &[p("gain", 0.0, 24.0, 0.0), p("ceiling", -24.0, 0.0, -1.0),
                                          p("release", 10.0, 1000.0, 100.0)]; P }
            // One amount for the whole mood, then the advanced three.
            AudioEffectKind::Mood => { const P: &[Parameter] = &[p("amount", 0.0, 1.0, 1.0), p("tone", -1.0, 1.0, 0.0),
                                       p("space", 0.0, 2.0, 1.0), p("character", 0.0, 2.0, 1.0)]; P }
            AudioEffectKind::EnhanceVoice => { const P: &[Parameter] = &[p("strength", 0.0, 1.0, voice::DEFAULT_STRENGTH)]; P }
            // 0 mono, 1 as it is, 2 twice as wide.
            AudioEffectKind::StereoWidth => { const P: &[Parameter] = &[p("width", 0.0, 2.0, 1.0)]; P }
        }
    }
}

/// An effect on a clip's sound, read from the project: its settings in the order of `kind.parameters()`, a
/// missing one at its default.
#[derive(Clone, Debug, PartialEq)]
pub struct AudioEffect {
    pub kind: AudioEffectKind,
    pub enabled: bool,
    pub settings: Vec<Animatable>,
    /// For noise reduction and Enhance voice: the noise learned from the clip; None: followed as it plays.
    pub noise_profile: Option<NoiseProfile>,
    /// For a sound mood: which (a mood this version doesn't know plays as the first, as on the iPad).
    pub mood: moods::SoundMood,
    /// For Enhance voice: the microphone it is tuned for (unknown: general, as on the iPad).
    pub voice_mic: voice::VoiceMic,
}

impl AudioEffect {
    /// All settings at their defaults.
    pub fn new(kind: AudioEffectKind) -> AudioEffect {
        let settings = kind.parameters().iter().map(|p| Animatable::fixed(p.default)).collect();
        AudioEffect { kind, enabled: true, settings, noise_profile: None, mood: moods::SoundMood::ALL[0], voice_mic: voice::VoiceMic::General }
    }

    /// As saved (`{"id", "kind", "enabled", "parameters": {key: {"value", "keyframes"}}}`). None for a kind this
    /// app doesn't know (a newer iPad's): it is then simply not heard.
    pub fn from_json(v: &Value) -> Option<AudioEffect> {
        let kind = AudioEffectKind::from_name(v.get("kind")?.as_str()?)?;
        let saved = v.get("parameters");
        let settings = kind
            .parameters()
            .iter()
            .map(|p| Animatable::from_json(saved.and_then(|s| s.get(p.key))).unwrap_or(Animatable::fixed(p.default)))
            .collect();
        Some(AudioEffect {
            kind,
            enabled: v.get("enabled").and_then(Value::as_bool).unwrap_or(true),
            settings,
            noise_profile: NoiseProfile::from_json(v.get("noiseProfile")),
            mood: v.get("mood").and_then(Value::as_str).and_then(moods::SoundMood::from_name).unwrap_or(moods::SoundMood::ALL[0]),
            voice_mic: v.get("voiceMic").and_then(Value::as_str).and_then(voice::VoiceMic::from_name).unwrap_or(voice::VoiceMic::General),
        })
    }

    /// A clip's switched-on effects, in order.
    pub fn of_clip(clip: &Clip) -> Vec<AudioEffect> {
        clip.audio_effects.iter().filter_map(AudioEffect::from_json).filter(|e| e.enabled).collect()
    }

    /// Setting `i` at a source time, inside its range; the default when it isn't a number.
    pub fn value(&self, i: usize, source_time: Time) -> f64 {
        let p = self.kind.parameters()[i];
        let v = self.settings.get(i).map(|a| a.value_at(source_time)).unwrap_or(p.default);
        if v.is_finite() { v.clamp(p.min, p.max) } else { p.default }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Running effects
// ---------------------------------------------------------------------------------------------------------------

/// The sound processing of one effect with its memory. `configure` gets the settings in the order of the kind's
/// parameters and only recalculates filters when they changed.
enum Processor {
    Equalizer { low: Biquad, mid: Biquad, high: Biquad, last: [f64; 4] },
    Filter { filter: Biquad, shape: Shape, last: (f64, f64) },
    Compressor(Compressor),
    Gate(NoiseGate),
    Reverb { reverb: Reverb, mix: f64 },
    Delay { delay: Delay, feedback: f64, mix: f64 },
    Pitch(PitchShifter),
    VoiceEnhance { high_pass: Biquad, mud: Biquad, presence: Biquad, air: Biquad, compressor: Compressor, last: f64 },
    Denoise(Box<SpectralDenoiser>),
    DeEss(DeEsser),
    DeHum(DeHummer),
    Limiter(PeakLimiter),
    Mood(Box<moods::SoundMoodProcessor>),
    EnhanceVoice(Box<voice::VoiceEnhancer>),
    StereoWidth(f64),
}

impl Processor {
    fn new(effect: &AudioEffect, rate: f64, ch: usize) -> Processor {
        match effect.kind {
            AudioEffectKind::Equalizer => Processor::Equalizer {
                low: Biquad::new(ch), mid: Biquad::new(ch), high: Biquad::new(ch), last: [f64::NAN; 4],
            },
            AudioEffectKind::HighPass => Processor::Filter { filter: Biquad::new(ch), shape: Shape::HighPass, last: (f64::NAN, f64::NAN) },
            AudioEffectKind::LowPass => Processor::Filter { filter: Biquad::new(ch), shape: Shape::LowPass, last: (f64::NAN, f64::NAN) },
            AudioEffectKind::Compressor => Processor::Compressor(Compressor::new(rate)),
            AudioEffectKind::NoiseGate => Processor::Gate(NoiseGate::new(rate)),
            AudioEffectKind::Reverb => Processor::Reverb { reverb: Reverb::new(rate, ch), mix: 0.0 },
            AudioEffectKind::Delay => Processor::Delay { delay: Delay::new(rate, ch), feedback: 0.0, mix: 0.0 },
            AudioEffectKind::Pitch => Processor::Pitch(PitchShifter::new(rate, ch)),
            AudioEffectKind::VoiceEnhance => Processor::VoiceEnhance {
                high_pass: Biquad::new(ch), mud: Biquad::new(ch), presence: Biquad::new(ch), air: Biquad::new(ch),
                compressor: Compressor::new(rate), last: f64::NAN,
            },
            AudioEffectKind::Denoise => {
                let mut d = SpectralDenoiser::new(rate, ch);
                d.set_profile(effect.noise_profile.as_ref());
                Processor::Denoise(Box::new(d))
            }
            AudioEffectKind::DeEss => Processor::DeEss(DeEsser::new(rate, ch)),
            AudioEffectKind::DeHum => Processor::DeHum(DeHummer::new(rate, ch)),
            AudioEffectKind::Limiter => Processor::Limiter(PeakLimiter::new(rate)),
            AudioEffectKind::Mood => Processor::Mood(Box::new(moods::SoundMoodProcessor::new(effect.mood, rate, ch))),
            AudioEffectKind::StereoWidth => Processor::StereoWidth(1.0),
            AudioEffectKind::EnhanceVoice => {
                let mut e = voice::VoiceEnhancer::new(effect.voice_mic, rate, ch);
                e.set_profile(effect.noise_profile.as_ref());
                Processor::EnhanceVoice(Box::new(e))
            }
        }
    }

    fn configure(&mut self, v: &[f64], rate: f64) {
        match self {
            Processor::Equalizer { low, mid, high, last } => {
                let now = [v[0], v[1], v[2], v[3]];
                if now == *last { return; }
                *last = now;
                low.coefficients = Coefficients::new(Shape::LowShelf, 120.0, dsp::Q, v[0], rate);
                mid.coefficients = Coefficients::new(Shape::Peak, v[2], 1.0, v[1], rate);
                high.coefficients = Coefficients::new(Shape::HighShelf, 8000.0, dsp::Q, v[3], rate);
            }
            Processor::Filter { filter, shape, last } => {
                if (v[0], v[1]) == *last { return; }
                *last = (v[0], v[1]);
                filter.coefficients = Coefficients::new(*shape, v[0], v[1], 0.0, rate);
            }
            Processor::Compressor(c) => c.set(v[0], v[1], v[2], v[3], v[4]),
            Processor::Gate(g) => g.set(v[0]),
            Processor::Reverb { reverb, mix } => {
                *mix = v[0];
                reverb.set_size(v[1]);
            }
            Processor::Delay { delay, feedback, mix } => {
                delay.set_milliseconds(v[0]);
                *feedback = v[1];
                *mix = v[2];
            }
            Processor::Pitch(s) => s.set_semitones(v[0]),
            Processor::VoiceEnhance { high_pass, mud, presence, air, compressor, last } => {
                let a = v[0];
                if a == *last { return; }
                *last = a;
                high_pass.coefficients = Coefficients::new(Shape::HighPass, 80.0 + 40.0 * a, dsp::Q, 0.0, rate);
                mud.coefficients = Coefficients::new(Shape::Peak, 300.0, 1.0, -4.0 * a, rate);
                presence.coefficients = Coefficients::new(Shape::Peak, 3500.0, 0.8, 6.0 * a, rate);
                air.coefficients = Coefficients::new(Shape::HighShelf, 10_000.0, dsp::Q, 2.0 * a, rate);
                let threshold = -(12.0 + 12.0 * a);
                let ratio = 1.0 + 2.0 * a;
                // About half of what the compression takes off at the threshold's level comes back.
                let makeup = -threshold * (1.0 - 1.0 / ratio) * 0.5;
                compressor.set(threshold, ratio, 5.0, 120.0, makeup);
            }
            Processor::Denoise(d) => d.amount = v[0],
            Processor::DeEss(d) => d.set(v[0], v[1], v[2]),
            Processor::DeHum(d) => d.set(v[0], v[1], v[2]),
            Processor::Limiter(l) => l.set(v[1], v[2], v[0]),
            Processor::Mood(m) => m.set(v[0], v[1], v[2], v[3]),
            Processor::EnhanceVoice(e) => e.set_strength(v[0]),
            Processor::StereoWidth(w) => *w = v[0],
        }
    }

    fn process(&mut self, x: &mut [f32], ch: usize) {
        match self {
            Processor::Equalizer { low, mid, high, last } => {
                // A band at 0 dB is left out: it would change nothing.
                if last[0] != 0.0 { low.process(x, ch); }
                if last[1] != 0.0 { mid.process(x, ch); }
                if last[3] != 0.0 { high.process(x, ch); }
            }
            Processor::Filter { filter, .. } => filter.process(x, ch),
            Processor::Compressor(c) => c.process(x, ch),
            Processor::Gate(g) => g.process(x, ch),
            Processor::Reverb { reverb, mix } => reverb.process(x, ch, *mix),
            Processor::Delay { delay, feedback, mix } => delay.process(x, ch, *feedback, *mix),
            Processor::Pitch(s) => s.process(x, ch),
            Processor::VoiceEnhance { high_pass, mud, presence, air, compressor, .. } => {
                high_pass.process(x, ch);
                mud.process(x, ch);
                presence.process(x, ch);
                air.process(x, ch);
                compressor.process(x, ch);
            }
            Processor::Denoise(d) => d.process(x, ch),
            Processor::DeEss(d) => d.process(x, ch),
            Processor::DeHum(d) => d.process(x, ch),
            Processor::Limiter(l) => l.process(x, ch),
            Processor::Mood(m) => m.process(x, ch),
            Processor::EnhanceVoice(e) => e.process(x, ch),
            Processor::StereoWidth(w) => widen(x, ch, *w as f32),
        }
    }

    fn reset(&mut self) {
        match self {
            Processor::Equalizer { low, mid, high, .. } => { low.reset(); mid.reset(); high.reset(); }
            Processor::Filter { filter, .. } => filter.reset(),
            Processor::Compressor(c) => c.reset(),
            Processor::Gate(g) => g.reset(),
            Processor::Reverb { reverb, .. } => reverb.reset(),
            Processor::Delay { delay, .. } => delay.reset(),
            Processor::Pitch(s) => s.reset(),
            Processor::VoiceEnhance { high_pass, mud, presence, air, compressor, .. } => {
                high_pass.reset(); mud.reset(); presence.reset(); air.reset(); compressor.reset();
            }
            Processor::Denoise(d) => d.reset(),
            Processor::DeEss(d) => d.reset(),
            Processor::DeHum(d) => d.reset(),
            Processor::Limiter(l) => l.reset(),
            Processor::Mood(m) => m.reset(),
            Processor::EnhanceVoice(e) => e.reset(),
            Processor::StereoWidth(_) => {}
        }
    }
}

/// Mid/side width on interleaved samples: mid = (left + right) / 2 stays, side = (left − right) / 2 is multiplied by
/// `width`. One channel is left alone, and further channels of a surround sound too.
pub fn widen(x: &mut [f32], ch: usize, width: f32) {
    if ch < 2 || width == 1.0 { return; }
    for frame in x.chunks_exact_mut(ch) {
        let mid = (frame[0] + frame[1]) * 0.5;
        let side = (frame[0] - frame[1]) * 0.5 * width;
        frame[0] = mid + side;
        frame[1] = mid - side;
    }
}

/// A peak limiter with no look-ahead, so it adds no delay, as Swift's `PeakLimiter` (MixRouting.swift): the gain
/// drops at once to keep every sample at or under the ceiling and comes back over `release`; all channels share
/// one gain, so the stereo picture doesn't move.
pub struct PeakLimiter {
    rate: f64,
    ceiling: f32,
    input_gain: f32,
    recovery: f32,
    /// The gain now (1: nothing taken off).
    pub gain: f32,
}

impl PeakLimiter {
    pub fn new(rate: f64) -> PeakLimiter {
        let mut l = PeakLimiter { rate: if rate > 0.0 { rate } else { 48_000.0 }, ceiling: 1.0, input_gain: 1.0, recovery: 0.0, gain: 1.0 };
        l.set(-1.0, 100.0, 0.0);
        l
    }

    /// `ceiling` and `input_gain` in dB, `release_ms` the time to come back most of the way (about 63 %).
    pub fn set(&mut self, ceiling: f64, release_ms: f64, input_gain: f64) {
        let gain = |db: f64| if db.is_finite() { 10f64.powf(db / 20.0) } else { 0.0 };
        self.ceiling = gain(ceiling.min(0.0)) as f32;
        self.input_gain = gain(input_gain) as f32;
        let samples = (if release_ms.is_finite() { release_ms } else { 100.0 }).max(1.0) * self.rate / 1000.0;
        self.recovery = (1.0 - (-1.0 / samples).exp()) as f32;
    }

    pub fn reset(&mut self) { self.gain = 1.0; }

    /// In place, `ch` channels interleaved.
    pub fn process(&mut self, x: &mut [f32], ch: usize) {
        if ch == 0 { return; }
        let mut g = self.gain;
        for frame in x.chunks_exact_mut(ch) {
            let mut peak: f32 = 0.0;
            for s in frame.iter_mut() {
                *s *= self.input_gain;
                peak = peak.max(s.abs());
            }
            g += (1.0 - g) * self.recovery;
            if peak * g > self.ceiling { g = self.ceiling / peak; }
            for s in frame.iter_mut() { *s *= g; }
        }
        self.gain = g;
    }
}

/// Settings are read once per stretch of this many frames (a few milliseconds), as the iPad reads them once per
/// buffer: keyframed settings move smoothly enough, and filters aren't recalculated for every sample.
pub const STRETCH: usize = 256;

/// One clip's effects with their memory, for sound at one rate and number of channels. Made off the sound thread
/// (it allocates); `run` and `reset` don't.
pub struct EffectChain {
    rate: f64,
    channels: usize,
    units: Vec<(AudioEffect, Processor)>,
    values: Vec<f64>,
}

impl EffectChain {
    pub fn new(effects: &[AudioEffect], rate: u32, channels: usize) -> EffectChain {
        let (rate, channels) = (rate.max(1) as f64, channels.max(1));
        let units = effects.iter().filter(|e| e.enabled).map(|e| (e.clone(), Processor::new(e, rate, channels))).collect();
        EffectChain { rate, channels, units, values: Vec::with_capacity(8) }
    }

    pub fn is_empty(&self) -> bool { self.units.is_empty() }

    /// Takes new settings for the same effects (an edit while playing), keeping what the effects hold (an echo
    /// going on). False, changing nothing, when the effects themselves differ: make a new chain then.
    pub fn retune(&mut self, effects: &[AudioEffect]) -> bool {
        if !self.fits(effects) { return false; }
        let on: Vec<&AudioEffect> = effects.iter().filter(|e| e.enabled).collect();
        for (e, (u, _)) in on.into_iter().zip(self.units.iter_mut()) { *u = e.clone(); }
        true
    }

    /// Whether `retune` would take these effects: the same kinds in the same order.
    pub fn fits(&self, effects: &[AudioEffect]) -> bool {
        let mut on = effects.iter().filter(|e| e.enabled);
        self.units.iter().all(|(u, _)| on.next().is_some_and(|e| e.kind == u.kind && e.noise_profile == u.noise_profile))
            && on.next().is_none()
    }

    /// Forgets all sound held in the effects (echoes, reverb tails, compressor levels).
    pub fn reset(&mut self) {
        for (_, p) in &mut self.units { p.reset(); }
    }

    /// Processes interleaved frames in place with every effect's settings at `source_time` (the clip's source time
    /// of the first frame). Use `run_clip` to have the settings follow their keyframes.
    pub fn run(&mut self, x: &mut [f32], source_time: Time) {
        let ch = self.channels;
        let whole = x.len() / ch * ch;
        let x = &mut x[..whole];
        for (effect, processor) in &mut self.units {
            self.values.clear();
            self.values.extend((0..effect.kind.parameters().len()).map(|i| effect.value(i, source_time)));
            processor.configure(&self.values, self.rate);
            processor.process(x, ch);
        }
    }

    /// Processes interleaved frames whose first is heard at timeline time `start`, each `flicks_per_frame` after
    /// the one before, in stretches of `STRETCH` frames; each stretch's settings are those at its first frame's
    /// source time in `clip`.
    pub fn run_clip(&mut self, x: &mut [f32], clip: &Clip, start: Time, flicks_per_frame: f64) {
        if self.units.is_empty() { return; }
        let ch = self.channels;
        for (k, stretch) in x.chunks_mut(STRETCH * ch).enumerate() {
            let t = start + Time(((k * STRETCH) as f64 * flicks_per_frame).round() as i64);
            self.run(stretch, clip.source_time(t));
        }
    }

    /// As `run_clip`, for effects whose keyframes are timeline times (a mixer strip's).
    pub fn run_timeline(&mut self, x: &mut [f32], start: Time, flicks_per_frame: f64) {
        if self.units.is_empty() { return; }
        let ch = self.channels;
        for (k, stretch) in x.chunks_mut(STRETCH * ch).enumerate() {
            self.run(stretch, start + Time(((k * STRETCH) as f64 * flicks_per_frame).round() as i64));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stereo_width_squeezes_to_mono_leaves_as_is_and_spreads() {
        let original = [0.8f32, 0.2, -0.4, 0.4];
        // 1: nothing changes.
        let mut x = original;
        widen(&mut x, 2, 1.0);
        assert_eq!(x, original);
        // 0: both sides the mid.
        let mut x = original;
        widen(&mut x, 2, 0.0);
        assert!((x[0] - 0.5).abs() < 1e-6 && (x[1] - 0.5).abs() < 1e-6 && x[2].abs() < 1e-6 && x[3].abs() < 1e-6, "{x:?}");
        // 2: the difference doubles, the sum stays.
        let mut x = original;
        widen(&mut x, 2, 2.0);
        assert!(((x[0] - x[1]) - 1.2).abs() < 1e-6 && ((x[0] + x[1]) - 1.0).abs() < 1e-6, "{x:?}");
        // A mono sound is left alone.
        let mut mono = [0.3f32, 0.6];
        widen(&mut mono, 1, 0.0);
        assert_eq!(mono, [0.3, 0.6]);
        assert_eq!(AudioEffectKind::from_name("stereoWidth"), Some(AudioEffectKind::StereoWidth));
        assert_eq!(AudioEffectKind::StereoWidth.parameters()[0].default, 1.0);
    }

    #[test]
    fn the_limiter_keeps_peaks_under_its_ceiling_and_lets_go() {
        let mut l = PeakLimiter::new(48_000.0);
        l.set(-6.0, 50.0, 6.0);
        let ceiling = 10f32.powf(-6.0 / 20.0);
        // A loud stereo tone, made louder by the input gain: never over the ceiling.
        let mut x: Vec<f32> = (0..9600).flat_map(|i| { let v = (i as f32 * 0.05).sin() * 0.9; [v, -v] }).collect();
        l.process(&mut x, 2);
        assert!(x.iter().all(|s| s.abs() <= ceiling + 1e-6));
        // Then quiet sound: the gain comes back up.
        let mut quiet = vec![0.01f32; 2 * 48_000];
        l.process(&mut quiet, 2);
        assert!(l.gain > 0.99, "{}", l.gain);
    }

    #[test]
    fn filters_and_limiter_read_swift_settings() {
        let saved = serde_json::json!({"kind": "lowPass", "parameters": {"frequency": {"value": 120.0}, "resonance": {"value": 4.0}}});
        let e = AudioEffect::from_json(&saved).unwrap();
        assert_eq!(e.value(0, Time::ZERO), 120.0);
        assert_eq!(e.value(1, Time::ZERO), 4.0);
        assert!(AudioEffectKind::from_name("limiter").is_some());
        let chain = EffectChain::new(&[e, AudioEffect::new(AudioEffectKind::Limiter)], 48_000, 2);
        assert!(!chain.is_empty());
    }
    use serde_json::json;
    use std::f64::consts::PI;

    const RATE: u32 = 48_000;

    fn sine(frequency: f64, amplitude: f32, frames: usize) -> Vec<f32> {
        (0..frames).flat_map(|i| {
            let s = amplitude * (2.0 * PI * frequency * i as f64 / RATE as f64).sin() as f32;
            [s, s]
        }).collect()
    }

    fn peak(x: &[f32]) -> f32 { x.iter().fold(0.0, |m, s| m.max(s.abs())) }

    fn effect(kind: &str, parameters: Value) -> AudioEffect {
        AudioEffect::from_json(&json!({"id": "A", "kind": kind, "enabled": true, "parameters": parameters})).unwrap()
    }

    fn run(e: &AudioEffect, x: &mut [f32]) {
        let mut chain = EffectChain::new(std::slice::from_ref(e), RATE, 2);
        chain.run_clip(x, &Clip::new(Default::default(), Time::ZERO, Time::seconds(100.0)), Time::ZERO,
                       Time::PER_SECOND as f64 / RATE as f64);
    }

    #[test]
    fn reads_effects_with_defaults() {
        let e = effect("compressor", json!({"threshold": {"value": -30.0, "keyframes": []}, "ratio": {"value": 99.0}}));
        assert_eq!(e.kind, AudioEffectKind::Compressor);
        assert_eq!(e.value(0, Time::ZERO), -30.0);
        assert_eq!(e.value(1, Time::ZERO), 20.0, "kept inside its range");
        assert_eq!(e.value(2, Time::ZERO), 10.0, "missing: its default");
        let bare = AudioEffect::from_json(&json!({"kind": "reverb"})).unwrap();
        assert!(bare.enabled);
        assert_eq!(bare.settings, AudioEffect::new(AudioEffectKind::Reverb).settings);
        assert!(AudioEffect::from_json(&json!({"kind": "flanger"})).is_none());
        assert!(AudioEffect::from_json(&json!({"parameters": {}})).is_none());
        let off = AudioEffect::from_json(&json!({"kind": "pitch", "enabled": false})).unwrap();
        assert!(EffectChain::new(&[off], RATE, 2).is_empty());
        for kind in AudioEffectKind::ALL {
            for p in kind.parameters() { assert!(p.min <= p.default && p.default <= p.max, "{kind:?} {}", p.key); }
        }
    }

    #[test]
    fn keyframed_settings_follow_source_time() {
        let mut clip = Clip::new(Default::default(), Time::seconds(10.0), Time::seconds(4.0));
        clip.source_start = Time::seconds(1.0);
        clip.speed = 2.0;
        // Mix 0 at source 1 s, 1 at source 5 s.
        let e = effect("delay", json!({"mix": {"value": 0.3, "keyframes": [
            {"time": Time::seconds(1.0).0, "value": 0.0}, {"time": Time::seconds(5.0).0, "value": 1.0, "easing": "hold"}]}}));
        assert_eq!(e.value(2, clip.source_time(Time::seconds(10.0))), 0.0);
        assert!((e.value(2, clip.source_time(Time::seconds(11.0))) - 0.5).abs() < 1e-9);
        assert_eq!(e.value(2, clip.source_time(Time::seconds(14.0))), 1.0);
        // Running at the clip's start: dry only (mix 0), so the sound passes unchanged.
        let mut chain = EffectChain::new(&[e], RATE, 2);
        let orig = sine(300.0, 0.5, 200);
        let mut x = orig.clone();
        chain.run_clip(&mut x, &clip, Time::seconds(10.0), Time::PER_SECOND as f64 / RATE as f64);
        assert_eq!(x, orig);
    }

    #[test]
    fn identity_settings_change_nothing() {
        let orig = sine(440.0, 0.5, 4800);
        for (kind, params) in [
            ("equalizer", json!({})),
            ("pitch", json!({})),
            ("reverb", json!({"mix": {"value": 0.0}})),
            ("delay", json!({"mix": {"value": 0.0}})),
            ("compressor", json!({"threshold": {"value": 0.0}, "ratio": {"value": 1.0}})),
            ("noiseGate", json!({"threshold": {"value": -90.0}})),
            ("deHum", json!({"amount": {"value": 0.0}})),
            ("deEss", json!({"range": {"value": 0.0}})),
        ] {
            let mut x = orig.clone();
            run(&effect(kind, params), &mut x);
            let skip = if kind == "noiseGate" { 960 } else { 0 }; // the gate opens over a millisecond (10 ms skipped)
            let worst = x.iter().zip(&orig).skip(skip).fold(0.0f32, |m, (a, b)| m.max((a - b).abs()));
            assert!(worst < 1e-4, "{kind}: {worst}");
        }
    }

    #[test]
    fn every_effect_at_its_range_ends_stays_sound() {
        for kind in AudioEffectKind::ALL {
            for end in [0usize, 1, 2] {
                let params: serde_json::Map<String, Value> = kind.parameters().iter().map(|p| {
                    let v = match end { 0 => p.min, 1 => p.max, _ => p.default };
                    (p.key.to_string(), json!({"value": v, "keyframes": []}))
                }).collect();
                let e = AudioEffect::from_json(&json!({"kind": kind.name(), "parameters": params})).unwrap();
                assert_eq!(e.kind, kind);
                let mut x = sine(1000.0, 0.8, 9600);
                run(&e, &mut x);
                assert!(x.iter().all(|s| s.is_finite()), "{kind:?} {end}");
                assert!(peak(&x) < 16.0, "{kind:?} {end}: {}", peak(&x));
            }
        }
    }

    #[test]
    fn filters_and_eq_do_their_job() {
        let mut hp = sine(50.0, 0.5, 48_000);
        run(&effect("highPass", json!({"frequency": {"value": 2000.0}})), &mut hp);
        assert!(peak(&hp[48_000..]) < 0.01);
        let mut lp = sine(10_000.0, 0.5, 48_000);
        run(&effect("lowPass", json!({"frequency": {"value": 500.0}})), &mut lp);
        assert!(peak(&lp[48_000..]) < 0.01);
        let mut eq = sine(1000.0, 0.25, 48_000);
        run(&effect("equalizer", json!({"mid": {"value": 12.0}, "midFrequency": {"value": 1000.0}})), &mut eq);
        assert!((peak(&eq[48_000..]) - 0.25 * 3.98).abs() < 0.02);
        // Voice enhance at 0: no shaping, only the gentlest compression (ratio 1).
        let orig = sine(1000.0, 0.25, 4800);
        let mut v = orig.clone();
        run(&effect("voiceEnhance", json!({"amount": {"value": 0.0}})), &mut v);
        // The 80 Hz high pass barely touches 1 kHz.
        assert!((peak(&v[4800..]) - 0.25).abs() < 0.01);
    }

    #[test]
    fn retune_keeps_state_only_for_the_same_effects() {
        let e = effect("delay", json!({}));
        let mut chain = EffectChain::new(std::slice::from_ref(&e), RATE, 2);
        let mut louder = e.clone();
        louder.settings[2] = Animatable::fixed(1.0);
        assert!(chain.retune(&[louder]));
        assert!(!chain.retune(&[effect("reverb", json!({}))]));
        assert!(!chain.retune(&[]));
        chain.reset();
    }

    /// The settings the app plays must have the ranges and defaults the core (and so the iPad) saves: a range
    /// narrower than the core's would silently change what a saved value sounds like.
    #[test]
    fn settings_agree_with_the_core() {
        for kind in AudioEffectKind::ALL {
            let core = editor_core::audio_effects::audio_effect_kind(kind.name()).unwrap_or_else(|| panic!("{} isn't in the core", kind.name()));
            for p in kind.parameters() {
                let c = core.param(p.key).unwrap_or_else(|| panic!("{}.{} isn't in the core", kind.name(), p.key));
                assert_eq!((p.min, p.max, p.default), (c.min, c.max, c.default), "{}.{}", kind.name(), p.key);
            }
        }
    }
}
