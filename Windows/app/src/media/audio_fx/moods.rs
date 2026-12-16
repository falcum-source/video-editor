//! Sound moods, as the iPad makes them (Core/Sources/EditorCore/SoundMoods.swift and MoodDSP.swift): one-tap
//! effects that make a sound seem to come from somewhere (behind a wall, under water, over a walkie-talkie, far
//! away) or from someone else (a robot, a monster). Each is a chain of small blocks, all turned by one `amount`
//! (0 the sound untouched, 1 the full mood), with three advanced settings: `tone` (darker or brighter), `space`
//! (less or more room) and `character` (less or more of what makes the mood).
//!
//! The blocks are written here rather than taken from dsp.rs: the moods glide their filters every few samples and
//! run frame by frame in doubles, and dsp.rs keeps its filter frequencies in a narrower range, so a mood built from
//! it would not sound quite like the iPad's.

use std::f64::consts::PI;

/// The moods, in the order to offer them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SoundMood {
    // Muffled
    BehindWall, NextRoom, Underwater, Muffled, EarRinging,
    // Devices
    PhoneCall, WalkieTalkie, Megaphone, CarRadio, SmallSpeaker,
    // Places
    FarAway, Helmet, SmallRoom, BigHall, Cave, Stadium,
    // Voices
    Slowed, Chipmunk, DeepVoice, Robot, Alien, Monster,
}

impl SoundMood {
    pub const ALL: [SoundMood; 22] = [
        SoundMood::BehindWall, SoundMood::NextRoom, SoundMood::Underwater, SoundMood::Muffled, SoundMood::EarRinging,
        SoundMood::PhoneCall, SoundMood::WalkieTalkie, SoundMood::Megaphone, SoundMood::CarRadio,
        SoundMood::SmallSpeaker, SoundMood::FarAway, SoundMood::Helmet, SoundMood::SmallRoom, SoundMood::BigHall,
        SoundMood::Cave, SoundMood::Stadium, SoundMood::Slowed, SoundMood::Chipmunk, SoundMood::DeepVoice,
        SoundMood::Robot, SoundMood::Alien, SoundMood::Monster,
    ];

    /// The name as saved in a project (`"mood": "behindWall"`).
    pub fn name(self) -> &'static str {
        match self {
            SoundMood::BehindWall => "behindWall",
            SoundMood::NextRoom => "nextRoom",
            SoundMood::Underwater => "underwater",
            SoundMood::Muffled => "muffled",
            SoundMood::EarRinging => "earRinging",
            SoundMood::PhoneCall => "phoneCall",
            SoundMood::WalkieTalkie => "walkieTalkie",
            SoundMood::Megaphone => "megaphone",
            SoundMood::CarRadio => "carRadio",
            SoundMood::SmallSpeaker => "smallSpeaker",
            SoundMood::FarAway => "farAway",
            SoundMood::Helmet => "helmet",
            SoundMood::SmallRoom => "smallRoom",
            SoundMood::BigHall => "bigHall",
            SoundMood::Cave => "cave",
            SoundMood::Stadium => "stadium",
            SoundMood::Slowed => "slowed",
            SoundMood::Chipmunk => "chipmunk",
            SoundMood::DeepVoice => "deepVoice",
            SoundMood::Robot => "robot",
            SoundMood::Alien => "alien",
            SoundMood::Monster => "monster",
        }
    }

    pub fn from_name(name: &str) -> Option<SoundMood> { SoundMood::ALL.into_iter().find(|m| m.name() == name) }

    /// The name to show.
    pub fn title(self) -> &'static str {
        match self {
            SoundMood::BehindWall => "Behind a wall",
            SoundMood::NextRoom => "Next room",
            SoundMood::Underwater => "Underwater",
            SoundMood::Muffled => "Muffled",
            SoundMood::EarRinging => "Ears ringing",
            SoundMood::PhoneCall => "Phone call",
            SoundMood::WalkieTalkie => "Walkie-talkie",
            SoundMood::Megaphone => "Megaphone",
            SoundMood::CarRadio => "Car radio",
            SoundMood::SmallSpeaker => "Small speaker",
            SoundMood::FarAway => "Far away",
            SoundMood::Helmet => "Inside a helmet",
            SoundMood::SmallRoom => "Small room",
            SoundMood::BigHall => "Big hall",
            SoundMood::Cave => "Cave",
            SoundMood::Stadium => "Stadium",
            SoundMood::Slowed => "Slowed and dreamy",
            SoundMood::Chipmunk => "Chipmunk",
            SoundMood::DeepVoice => "Deep voice",
            SoundMood::Robot => "Robot",
            SoundMood::Alien => "Alien",
            SoundMood::Monster => "Monster",
        }
    }

    /// One line for menus and search.
    pub fn summary(self) -> &'static str {
        match self {
            SoundMood::BehindWall => "Dull and quiet, as if heard through a wall.",
            SoundMood::NextRoom => "Softer and roomier, from the room next door.",
            SoundMood::Underwater => "Deep muffle with a slow wobble and bubbles.",
            SoundMood::Muffled => "Strongly muffled, like covered ears.",
            SoundMood::EarRinging => "Muffled with a high ringing, like after a flashbang; fades back from the playhead.",
            SoundMood::PhoneCall => "Thin, narrow and a little crunchy.",
            SoundMood::WalkieTalkie => "Narrow and distorted, with hiss and a squelch at the end.",
            SoundMood::Megaphone => "Loud, honky and distorted with a short slap.",
            SoundMood::CarRadio => "Boomy little speakers in a car.",
            SoundMood::SmallSpeaker => "From a phone or laptop speaker in the room.",
            SoundMood::FarAway => "Quieter, duller and further back in a big space.",
            SoundMood::Helmet => "Boxy and close, inside a helmet or mask.",
            SoundMood::SmallRoom => "A short, close room.",
            SoundMood::BigHall => "A long, wide hall.",
            SoundMood::Cave => "Dark tail and echoes off the rock.",
            SoundMood::Stadium => "Huge space with echoes from the stands.",
            SoundMood::Slowed => "A little lower with a soft, wide tail.",
            SoundMood::Chipmunk => "Pitched way up.",
            SoundMood::DeepVoice => "Pitched down with more body.",
            SoundMood::Robot => "Metallic ring-modulated voice.",
            SoundMood::Alien => "Warbling, ringing and a little higher.",
            SoundMood::Monster => "Very low, rough and big.",
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Recipes
// ---------------------------------------------------------------------------------------------------------------

/// What a mood is made of, at `amount` 1 with `tone` 0, `space` 1 and `character` 1. Blocks run in this order:
/// pitch, noise (hiss, squelch), high passes, low passes, bells and shelves, comb, ring modulation, wobble, tremolo,
/// distortion, gain, bubbles, then the room (reverb, echo) and the ringing tone.
#[derive(Clone, Copy, Debug)]
struct Recipe {
    /// Semitones (character scales it).
    pitch: f64,
    /// Cascaded 12 dB/octave high passes (Hz) and their resonance.
    high_pass: &'static [f64],
    high_pass_q: f64,
    /// Cascaded low passes (Hz); the first has `low_pass_q`, the others are flat.
    low_pass: &'static [f64],
    low_pass_q: f64,
    /// Bells: frequency (Hz), q (frequency / bandwidth) and gain (dB).
    bells: &'static [(f64, f64, f64)],
    /// Frequency (Hz) and gain (dB).
    low_shelf: Option<(f64, f64)>,
    /// A short resonant comb: delay (ms) and feedback.
    comb_ms: f64, comb_feedback: f64,
    /// Carrier (Hz) and depth 0…1.
    ring_frequency: f64, ring_depth: f64,
    /// A moving delay, so the pitch sways: rate (Hz) and depth (ms).
    wobble_rate: f64, wobble_depth_ms: f64,
    tremolo_rate: f64, tremolo_depth: f64,
    /// Soft-clip drive (0 clean).
    drive: f64,
    /// dB.
    gain: f64,
    /// Hiss (dB below full scale) while there is sound, and the squelch when it stops.
    hiss: Option<f64>,
    squelch: bool,
    /// Bubbles a second.
    bubbles: f64,
    /// No reverb when `reverb_mix` is 0.
    reverb_mix: f64, reverb_size: f64, reverb_damping: f64, pre_delay_ms: f64,
    echo_ms: f64, echo_feedback: f64, echo_mix: f64,
    /// The level of the sound itself next to the room (far away: mostly room).
    dry: f64,
    /// Frequency (Hz) and level (dB).
    ring_tone: Option<(f64, f64)>,
}

#[allow(clippy::approx_constant)]
const FLAT_Q: f64 = 0.7071;

const PLAIN: Recipe = Recipe {
    pitch: 0.0, high_pass: &[], high_pass_q: FLAT_Q, low_pass: &[], low_pass_q: FLAT_Q, bells: &[], low_shelf: None,
    comb_ms: 0.0, comb_feedback: 0.0, ring_frequency: 0.0, ring_depth: 0.0, wobble_rate: 0.0, wobble_depth_ms: 0.0,
    tremolo_rate: 0.0, tremolo_depth: 0.0, drive: 0.0, gain: 0.0, hiss: None, squelch: false, bubbles: 0.0,
    reverb_mix: 0.0, reverb_size: 0.5, reverb_damping: 0.5, pre_delay_ms: 0.0, echo_ms: 0.0, echo_feedback: 0.0,
    echo_mix: 0.0, dry: 1.0, ring_tone: None,
};

impl Recipe {
    fn of(mood: SoundMood) -> Recipe {
        let p = PLAIN;
        match mood {
            // Walls let the lows through: a gentle double low pass, a little low-mid boom, a dark little room.
            SoundMood::BehindWall => Recipe {
                low_pass: &[650.0, 1800.0], low_pass_q: 0.55, bells: &[(180.0, 1.0, 4.0)],
                reverb_mix: 0.12, reverb_size: 0.3, reverb_damping: 0.7, pre_delay_ms: 8.0, gain: -6.0, ..p
            },
            SoundMood::NextRoom => Recipe {
                low_pass: &[1100.0, 3000.0], low_pass_q: 0.6, bells: &[(250.0, 1.0, 2.0)],
                reverb_mix: 0.25, reverb_size: 0.5, reverb_damping: 0.6, pre_delay_ms: 12.0, dry: 0.8, gain: -4.0, ..p
            },
            // A resonant low pass (the "boomy" water), a slow pitch sway and level wobble, bubbles.
            SoundMood::Underwater => Recipe {
                low_pass: &[420.0, 1000.0], low_pass_q: 1.4, bells: &[(250.0, 1.2, 4.0)],
                wobble_rate: 0.7, wobble_depth_ms: 3.0, tremolo_rate: 2.5, tremolo_depth: 0.15, bubbles: 3.0,
                reverb_mix: 0.18, reverb_size: 0.45, reverb_damping: 0.8, gain: -3.0, ..p
            },
            SoundMood::Muffled => Recipe {
                low_pass: &[450.0, 900.0], low_pass_q: 0.6, low_shelf: Some((150.0, 3.0)), gain: -6.0, ..p
            },
            SoundMood::EarRinging => Recipe {
                low_pass: &[350.0, 800.0], low_pass_q: 0.6, low_shelf: Some((150.0, 2.0)), gain: -9.0,
                ring_tone: Some((3600.0, -16.0)), ..p
            },
            SoundMood::PhoneCall => Recipe {
                high_pass: &[320.0, 320.0], low_pass: &[3400.0, 3400.0], bells: &[(1500.0, 1.0, 4.0)],
                drive: 1.8, gain: -2.0, ..p
            },
            SoundMood::WalkieTalkie => Recipe {
                high_pass: &[500.0, 500.0], low_pass: &[2700.0, 2700.0], bells: &[(1800.0, 1.2, 6.0)],
                drive: 5.0, gain: -4.0, hiss: Some(-34.0), squelch: true, ..p
            },
            SoundMood::Megaphone => Recipe {
                high_pass: &[550.0, 550.0], low_pass: &[4200.0, 6000.0], bells: &[(2000.0, 1.4, 8.0)],
                drive: 3.5, gain: -2.0, echo_ms: 120.0, echo_feedback: 0.15, echo_mix: 0.12, ..p
            },
            SoundMood::CarRadio => Recipe {
                high_pass: &[110.0], low_pass: &[6000.0, 9000.0],
                bells: &[(120.0, 1.2, 5.0), (2500.0, 1.0, -3.0)], drive: 1.5, gain: -2.0,
                reverb_mix: 0.08, reverb_size: 0.15, reverb_damping: 0.7, pre_delay_ms: 2.0, ..p
            },
            SoundMood::SmallSpeaker => Recipe {
                high_pass: &[650.0], high_pass_q: 1.3, low_pass: &[7500.0], bells: &[(2500.0, 1.2, 4.0)],
                drive: 1.3, gain: -3.0, ..p
            },
            // Air takes the highs, the lows don't carry; mostly the room is heard, after a gap.
            SoundMood::FarAway => Recipe {
                high_pass: &[180.0], low_pass: &[2200.0], low_pass_q: 0.6, reverb_mix: 0.5, reverb_size: 0.7,
                reverb_damping: 0.6, pre_delay_ms: 60.0, dry: 0.35, gain: -8.0, ..p
            },
            SoundMood::Helmet => Recipe {
                high_pass: &[120.0], low_pass: &[5000.0], bells: &[(500.0, 2.0, 6.0), (1200.0, 3.0, 3.0)],
                comb_ms: 1.6, comb_feedback: 0.45, reverb_mix: 0.08, reverb_size: 0.1, reverb_damping: 0.3,
                gain: -2.0, ..p
            },
            SoundMood::SmallRoom => Recipe {
                reverb_mix: 0.3, reverb_size: 0.35, reverb_damping: 0.5, pre_delay_ms: 4.0, dry: 0.9, ..p
            },
            SoundMood::BigHall => Recipe {
                reverb_mix: 0.4, reverb_size: 0.85, reverb_damping: 0.35, pre_delay_ms: 25.0, dry: 0.85, ..p
            },
            SoundMood::Cave => Recipe {
                reverb_mix: 0.45, reverb_size: 0.95, reverb_damping: 0.5, pre_delay_ms: 40.0, dry: 0.8,
                echo_ms: 320.0, echo_feedback: 0.35, echo_mix: 0.25, ..p
            },
            SoundMood::Stadium => Recipe {
                reverb_mix: 0.3, reverb_size: 0.9, reverb_damping: 0.4, pre_delay_ms: 30.0, dry: 0.85,
                echo_ms: 220.0, echo_feedback: 0.25, echo_mix: 0.2, ..p
            },
            SoundMood::Slowed => Recipe {
                pitch: -3.0, low_pass: &[7000.0], reverb_mix: 0.35, reverb_size: 0.8, reverb_damping: 0.5,
                pre_delay_ms: 20.0, dry: 0.9, ..p
            },
            SoundMood::Chipmunk => Recipe { pitch: 7.0, high_pass: &[150.0], ..p },
            SoundMood::DeepVoice => Recipe { pitch: -6.0, low_shelf: Some((200.0, 3.0)), ..p },
            SoundMood::Robot => Recipe {
                high_pass: &[100.0], ring_frequency: 70.0, ring_depth: 0.8, comb_ms: 5.0, comb_feedback: 0.55,
                drive: 1.2, gain: 3.0, ..p
            },
            SoundMood::Alien => Recipe {
                pitch: 3.0, ring_frequency: 450.0, ring_depth: 0.5, wobble_rate: 5.0, wobble_depth_ms: 1.2,
                gain: 3.0, reverb_mix: 0.2, reverb_size: 0.5, reverb_damping: 0.5, pre_delay_ms: 10.0, ..p
            },
            SoundMood::Monster => Recipe {
                pitch: -8.0, low_shelf: Some((150.0, 5.0)), drive: 2.5, gain: -4.0, reverb_mix: 0.15,
                reverb_size: 0.6, reverb_damping: 0.7, pre_delay_ms: 5.0, ..p
            },
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Filters (the audio EQ cookbook, with the frequency kept where the iPad keeps it)
// ---------------------------------------------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq)]
struct Section { b0: f64, b1: f64, b2: f64, a1: f64, a2: f64 }

impl Section {
    const IDENTITY: Section = Section { b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0 };

    fn angle(frequency: f64, rate: f64) -> f64 { 2.0 * PI * frequency.max(1.0).min(rate * 0.49) / rate }

    fn high_pass(frequency: f64, q: f64, rate: f64) -> Section {
        let w = Section::angle(frequency, rate);
        let (c, alpha) = (w.cos(), w.sin() / (2.0 * q.max(0.05)));
        let a0 = 1.0 + alpha;
        Section { b0: (1.0 + c) / 2.0 / a0, b1: -(1.0 + c) / a0, b2: (1.0 + c) / 2.0 / a0, a1: -2.0 * c / a0,
                  a2: (1.0 - alpha) / a0 }
    }

    fn low_pass(frequency: f64, q: f64, rate: f64) -> Section {
        let w = Section::angle(frequency, rate);
        let (c, alpha) = (w.cos(), w.sin() / (2.0 * q.max(0.05)));
        let a0 = 1.0 + alpha;
        Section { b0: (1.0 - c) / 2.0 / a0, b1: (1.0 - c) / a0, b2: (1.0 - c) / 2.0 / a0, a1: -2.0 * c / a0,
                  a2: (1.0 - alpha) / a0 }
    }

    /// `q` = frequency / bandwidth.
    fn peak(frequency: f64, q: f64, gain: f64, rate: f64) -> Section {
        let w = Section::angle(frequency, rate);
        let a = 10f64.powf(gain / 40.0);
        let (alpha, c) = (w.sin() / (2.0 * q.max(0.05)), w.cos());
        let a0 = 1.0 + alpha / a;
        Section { b0: (1.0 + alpha * a) / a0, b1: -2.0 * c / a0, b2: (1.0 - alpha * a) / a0, a1: -2.0 * c / a0,
                  a2: (1.0 - alpha / a) / a0 }
    }

    /// Slope 1.
    fn low_shelf(frequency: f64, gain: f64, rate: f64) -> Section {
        let w = Section::angle(frequency, rate);
        let (c, a) = (w.cos(), 10f64.powf(gain / 40.0));
        let s = 2.0 * a.sqrt() * w.sin() / 2.0 * 2f64.sqrt();
        let a0 = (a + 1.0) + (a - 1.0) * c + s;
        Section {
            b0: a * ((a + 1.0) - (a - 1.0) * c + s) / a0,
            b1: 2.0 * a * ((a - 1.0) - (a + 1.0) * c) / a0,
            b2: a * ((a + 1.0) - (a - 1.0) * c - s) / a0,
            a1: -2.0 * ((a - 1.0) + (a + 1.0) * c) / a0,
            a2: ((a + 1.0) + (a - 1.0) * c - s) / a0,
        }
    }

    #[cfg(test)]
    fn magnitude(&self, frequency: f64, rate: f64) -> f64 {
        let w = 2.0 * PI * frequency / rate;
        let nr = self.b0 + self.b1 * w.cos() + self.b2 * (2.0 * w).cos();
        let ni = -(self.b1 * w.sin() + self.b2 * (2.0 * w).sin());
        let dr = 1.0 + self.a1 * w.cos() + self.a2 * (2.0 * w).cos();
        let di = -(self.a1 * w.sin() + self.a2 * (2.0 * w).sin());
        ((nr * nr + ni * ni) / (dr * dr + di * di).max(f64::MIN_POSITIVE)).sqrt()
    }
}

/// One section's memory for one channel (transposed direct form II).
#[derive(Clone, Copy, Debug, Default)]
struct Memory { z1: f64, z2: f64 }

impl Memory {
    #[inline(always)]
    fn run(&mut self, x: f64, s: &Section) -> f64 {
        let y = s.b0 * x + self.z1;
        self.z1 = s.b1 * x - s.a1 * y + self.z2;
        self.z2 = s.b2 * x - s.a2 * y;
        y
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Shapers and sources
// ---------------------------------------------------------------------------------------------------------------

/// `tanh(drive·x) / tanh(drive)`: a full-scale peak stays full scale, quiet sound comes up (the crunch).
#[inline(always)]
fn soft_clip(x: f64, drive: f64) -> f64 { if drive > 1e-3 { (drive * x).tanh() / drive.tanh() } else { x } }

#[derive(Clone, Copy, Debug)]
struct Sine { frequency: f64, phase: f64, rate: f64 }

impl Sine {
    fn new(frequency: f64, rate: f64, phase: f64) -> Sine { Sine { frequency, phase, rate } }

    #[inline(always)]
    fn next(&mut self) -> f64 {
        let out = (2.0 * PI * self.phase).sin();
        self.phase += self.frequency / self.rate;
        if self.phase >= 1.0 { self.phase -= self.phase.floor(); }
        out
    }

    fn reset(&mut self, phase: f64) { self.phase = phase; }
}

/// The sound times a sine: depth 0 leaves it alone, 1 is the full metallic robot.
#[derive(Clone, Copy, Debug)]
struct RingModulator { carrier: Sine }

impl RingModulator {
    #[inline(always)]
    fn gain(&mut self, depth: f64) -> f64 { 1.0 - depth + depth * self.carrier.next() }
}

/// A steady tone whose level follows its target smoothly: the ringing in the ears.
#[derive(Clone, Copy, Debug)]
struct ToneGenerator { oscillator: Sine, level: f64, rise: f64, fall: f64 }

impl ToneGenerator {
    fn new(frequency: f64, rate: f64, attack: f64, release: f64) -> ToneGenerator {
        ToneGenerator {
            oscillator: Sine::new(frequency, rate, 0.0),
            level: 0.0,
            rise: 1.0 - (-1.0 / (attack * rate).max(1.0)).exp(),
            fall: 1.0 - (-1.0 / (release * rate).max(1.0)).exp(),
        }
    }

    #[inline(always)]
    fn next(&mut self, target: f64) -> f64 {
        self.level += (target - self.level) * if target > self.level { self.rise } else { self.fall };
        if self.level < 1e-9 { self.level = 0.0; }
        self.level * self.oscillator.next()
    }

    fn reset(&mut self) { self.level = 0.0; self.oscillator.reset(0.0); }
}

/// White noise from a fixed seed (xorshift), so a render is the same every time, and the same as the iPad's.
#[derive(Clone, Copy, Debug)]
struct Noise { state: u32, seed: u32 }

impl Noise {
    fn new(seed: u32) -> Noise {
        let seed = if seed == 0 { 1 } else { seed };
        Noise { state: seed, seed }
    }

    /// 0…1.
    #[inline(always)]
    fn next_unit(&mut self) -> f64 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        self.state as f64 / u32::MAX as f64
    }

    /// −1…1.
    #[inline(always)]
    fn next(&mut self) -> f64 { self.next_unit() * 2.0 - 1.0 }

    fn reset(&mut self) { self.state = self.seed; }
}

/// Follows a level: fast up, slow down.
#[derive(Clone, Copy, Debug)]
struct EnvelopeFollower { value: f64, up: f64, down: f64 }

impl EnvelopeFollower {
    fn new(attack: f64, release: f64, rate: f64) -> EnvelopeFollower {
        EnvelopeFollower {
            value: 0.0,
            up: 1.0 - (-1.0 / (attack * rate).max(1.0)).exp(),
            down: 1.0 - (-1.0 / (release * rate).max(1.0)).exp(),
        }
    }

    #[inline(always)]
    fn run(&mut self, x: f64) -> f64 {
        let a = x.abs();
        self.value += (a - self.value) * if a > self.value { self.up } else { self.down };
        if self.value < 1e-12 { self.value = 0.0; }
        self.value
    }

    fn reset(&mut self) { self.value = 0.0; }
}

#[derive(Clone, Copy, Debug, Default)]
struct Voice { phase: f64, frequency: f64, amplitude: f64, age: usize }

/// Underwater bubbles: now and then a short blip whose pitch rises quickly as it dies away, two at a time at most.
#[derive(Clone, Copy, Debug)]
struct Bubbles { voices: [Voice; 2], noise: Noise, rate: f64, rise: f64, decay: f64, attack: usize, life: usize }

impl Bubbles {
    fn new(rate: f64) -> Bubbles {
        let mut b = Bubbles {
            voices: [Voice::default(); 2],
            noise: Noise::new(0x1234_5677),
            rate,
            // An octave up in 40 ms.
            rise: 2f64.powf(1.0 / (0.04 * rate)),
            decay: (-1.0 / (0.012 * rate)).exp(),
            attack: ((0.002 * rate) as usize).max(1),
            life: (0.06 * rate) as usize,
        };
        b.reset();
        b
    }

    #[inline(always)]
    fn run(v: &mut Voice, rate: f64, rise: f64, decay: f64, attack: usize, life: usize) -> f64 {
        if v.age >= life { return 0.0; }
        let fade_in = if v.age < attack { v.age as f64 / attack as f64 } else { 1.0 };
        let out = (2.0 * PI * v.phase).sin() * v.amplitude * fade_in;
        v.phase += v.frequency / rate;
        if v.phase >= 1.0 { v.phase -= 1.0; }
        v.frequency *= rise;
        if v.age >= attack { v.amplitude *= decay; }
        v.age += 1;
        out
    }

    /// `per_second` bubbles a second on average.
    #[inline(always)]
    fn next(&mut self, per_second: f64) -> f64 {
        if per_second > 0.0 && self.noise.next_unit() < per_second / self.rate {
            let fresh = Voice {
                frequency: 350.0 + 800.0 * self.noise.next_unit(),
                amplitude: 0.5 + 0.5 * self.noise.next_unit(),
                ..Voice::default()
            };
            if self.voices[0].age >= self.life { self.voices[0] = fresh; }
            else if self.voices[1].age >= self.life { self.voices[1] = fresh; }
        }
        let (rate, rise, decay, attack, life) = (self.rate, self.rise, self.decay, self.attack, self.life);
        let [a, b] = &mut self.voices;
        Bubbles::run(a, rate, rise, decay, attack, life) + Bubbles::run(b, rate, rise, decay, attack, life)
    }

    fn reset(&mut self) {
        self.voices = [Voice { age: self.life, ..Voice::default() }; 2];
        self.noise.reset();
    }
}

/// A walkie-talkie's squelch: open while there is sound (through gaps shorter than 0.15 s, between words); when it
/// closes after at least a quarter of a second, a short burst of noise like letting go of the talk button.
#[derive(Clone, Copy, Debug)]
struct Squelch {
    envelope: EnvelopeFollower,
    open: f64,
    open_for: usize,
    hold_left: usize,
    burst_left: usize,
    minimum_open: usize,
    hold: usize,
    burst_length: usize,
    smooth: f64,
}

impl Squelch {
    const THRESHOLD: f64 = 0.006;

    fn new(rate: f64) -> Squelch {
        Squelch {
            envelope: EnvelopeFollower::new(0.002, 0.02, rate),
            open: 0.0,
            open_for: 0,
            hold_left: 0,
            burst_left: 0,
            minimum_open: (0.25 * rate) as usize,
            hold: (0.15 * rate) as usize,
            burst_length: ((0.15 * rate) as usize).max(1),
            smooth: 1.0 - (-1.0 / (0.02 * rate)).exp(),
        }
    }

    /// One sample of the (mono) input: how open the carrier is (0…1) and the burst's level now (0…1).
    #[inline(always)]
    fn run(&mut self, x: f64) -> (f64, f64) {
        if self.envelope.run(x) > Squelch::THRESHOLD { self.hold_left = self.hold; }
        else if self.hold_left > 0 { self.hold_left -= 1; }
        let on = self.hold_left > 0;
        if on { self.open_for += 1; } else {
            if self.open_for >= self.minimum_open { self.burst_left = self.burst_length; }
            self.open_for = 0;
        }
        self.open += (if on { 1.0 } else { 0.0 } - self.open) * self.smooth;
        let mut burst = 0.0;
        if self.burst_left > 0 {
            let t = self.burst_left as f64 / self.burst_length as f64;
            burst = t * t;
            self.burst_left -= 1;
        }
        (self.open, burst)
    }

    fn reset(&mut self) {
        self.envelope.reset();
        self.open = 0.0;
        self.open_for = 0;
        self.hold_left = 0;
        self.burst_left = 0;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Delay lines
// ---------------------------------------------------------------------------------------------------------------

/// A delay line per channel read at any (fractional) delay. It keeps single-precision samples, as the iPad's does,
/// so the two round the same way.
struct DelayLine { channels: usize, length: usize, memory: Vec<f32>, write: usize }

impl DelayLine {
    /// `max_seconds` of memory per channel.
    fn new(channels: usize, max_seconds: f64, rate: f64) -> DelayLine {
        let channels = channels.max(1);
        let length = ((max_seconds * rate) as i64 + 4).max(4) as usize;
        DelayLine { channels, length, memory: vec![0.0; channels * length], write: 0 }
    }

    fn reset(&mut self) {
        self.memory.iter_mut().for_each(|m| *m = 0.0);
        self.write = 0;
    }

    /// What was written `delay` samples ago (1…length − 2), in channel `c`.
    #[inline(always)]
    fn read(&self, c: usize, delay: f64) -> f64 {
        let d = delay.max(1.0).min((self.length - 2) as f64);
        let mut at = self.write as f64 - d;
        if at < 0.0 { at += self.length as f64; }
        let i0 = at as usize;
        let frac = at - i0 as f64;
        let i1 = if i0 + 1 == self.length { 0 } else { i0 + 1 };
        let line = &self.memory[c * self.length..(c + 1) * self.length];
        line[i0] as f64 + (line[i1] as f64 - line[i0] as f64) * frac
    }

    /// Stores this sample of channel `c` (call `advance()` once after every channel's).
    #[inline(always)]
    fn put(&mut self, c: usize, x: f64) {
        let v = x as f32;
        // Tiny leftovers would turn into denormal numbers, which are very slow.
        self.memory[c * self.length + self.write] = if v.abs() < 1e-20 { 0.0 } else { v };
    }

    #[inline(always)]
    fn advance(&mut self) { self.write = if self.write + 1 == self.length { 0 } else { self.write + 1 }; }
}

/// A pitch shifter that keeps the speed: two read heads sweep through a short delay line at the new speed, each
/// faded in and out (triangle windows half a window apart, which add up to one). The ratio can change every sample
/// without clicks.
struct PitchShifter {
    line: DelayLine,
    window: f64,
    phase: f64,
    /// Samples written since the last reset (up to two windows): the output fades in over the second window, so a
    /// start from silence doesn't jump when the heads first reach sound.
    filled: f64,
}

impl PitchShifter {
    fn new(channels: usize, rate: f64) -> PitchShifter {
        PitchShifter { line: DelayLine::new(channels, 0.12, rate), window: (0.05 * rate).round(), phase: 0.0, filled: 0.0 }
    }

    fn reset(&mut self) {
        self.line.reset();
        self.phase = 0.0;
        self.filled = 0.0;
    }

    /// Only remembers a frame (while the shifter isn't heard), so it is ready when it is.
    #[inline(always)]
    fn prime(&mut self, frame: &[f64]) {
        for (c, &x) in frame.iter().enumerate().take(self.line.channels) { self.line.put(c, x); }
        self.line.advance();
        if self.filled < 2.0 * self.window { self.filled += 1.0; }
    }

    /// Shifts one frame in place, by `ratio` (2 an octave up).
    #[inline(always)]
    fn run(&mut self, frame: &mut [f64], ratio: f64) {
        let n = frame.len().min(self.line.channels);
        self.prime(&frame[..n]);
        let phase = self.phase;
        let q = if phase + 0.5 < 1.0 { phase + 0.5 } else { phase - 0.5 };
        let mut g1 = 1.0 - (2.0 * phase - 1.0).abs();
        let mut g2 = 1.0 - g1;
        if self.filled < 2.0 * self.window {
            let fade = (self.filled - self.window - 1.0).max(0.0) / (self.window - 1.0);
            g1 *= fade;
            g2 *= fade;
        }
        for (c, x) in frame.iter_mut().enumerate().take(n) {
            *x = self.line.read(c, 1.0 + phase * self.window) * g1 + self.line.read(c, 1.0 + q * self.window) * g2;
        }
        self.phase += (1.0 - ratio) / self.window;
        if self.phase >= 1.0 { self.phase -= 1.0; } else if self.phase < 0.0 { self.phase += 1.0; }
    }
}

/// A small Schroeder/Freeverb-style reverb (four damped combs and two all-passes per channel, the channels a
/// little apart), with a pre-delay. `run` gives the wet sound of one frame.
struct MoodReverb {
    combs: Vec<DelayLine>,
    /// Per comb, per channel.
    comb_lengths: Vec<Vec<f64>>,
    allpasses: Vec<DelayLine>,
    allpass_lengths: Vec<Vec<f64>>,
    pre_delay: DelayLine,
    stores: Vec<f64>,
    channels: usize,
    feedback: f64,
    damp: f64,
    pre_delay_samples: f64,
    rate: f64,
}

impl MoodReverb {
    const COMB_TUNING: [usize; 4] = [1116, 1277, 1422, 1557];
    const ALLPASS_TUNING: [usize; 2] = [556, 341];
    const SPREAD: usize = 23;

    fn new(channels: usize, rate: f64) -> MoodReverb {
        let n = channels.max(1);
        let scale = rate / 44_100.0;
        let lengths = |tuning: usize| -> Vec<f64> {
            (0..n).map(|c| (((tuning + if c % 2 == 1 { MoodReverb::SPREAD } else { 0 }) as f64) * scale).round().max(2.0))
                .collect()
        };
        let comb_lengths: Vec<Vec<f64>> = MoodReverb::COMB_TUNING.iter().map(|&t| lengths(t)).collect();
        let allpass_lengths: Vec<Vec<f64>> = MoodReverb::ALLPASS_TUNING.iter().map(|&t| lengths(t)).collect();
        let line = |l: &Vec<f64>| {
            let longest = l.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            DelayLine::new(n, (longest + 4.0) / rate, rate)
        };
        MoodReverb {
            combs: comb_lengths.iter().map(line).collect(),
            allpasses: allpass_lengths.iter().map(line).collect(),
            comb_lengths,
            allpass_lengths,
            pre_delay: DelayLine::new(n, 0.2, rate),
            stores: vec![0.0; n * MoodReverb::COMB_TUNING.len()],
            channels: n,
            feedback: 0.84,
            damp: 0.3,
            pre_delay_samples: 1.0,
            rate,
        }
    }

    /// size 0…1 (how long it rings), damping 0…1 (how dark the tail gets), pre-delay ms (0…190).
    fn set(&mut self, size: f64, damping: f64, pre_delay_ms: f64) {
        self.feedback = 0.7 + 0.28 * size.clamp(0.0, 1.0);
        self.damp = damping.clamp(0.0, 0.95);
        self.pre_delay_samples = (pre_delay_ms.min(190.0) / 1000.0 * self.rate).max(1.0);
    }

    fn reset(&mut self) {
        self.combs.iter_mut().for_each(DelayLine::reset);
        self.allpasses.iter_mut().for_each(DelayLine::reset);
        self.pre_delay.reset();
        self.stores.iter_mut().for_each(|s| *s = 0.0);
    }

    /// Takes one frame and writes the wet sound to `wet` (about the input's level).
    #[inline(always)]
    fn run(&mut self, input: &[f64], wet: &mut [f64]) {
        let n = input.len().min(self.channels);
        for (c, &x) in input.iter().enumerate().take(n) { self.pre_delay.put(c, x); }
        self.pre_delay.advance();
        let comb_count = self.combs.len();
        for (c, w) in wet.iter_mut().enumerate().take(n) {
            let x = self.pre_delay.read(c, self.pre_delay_samples) * 0.06;
            let mut out = 0.0;
            for k in 0..comb_count {
                let line = &mut self.combs[k];
                let y = line.read(c, self.comb_lengths[k][c]);
                let s = c * comb_count + k;
                let mut store = y * (1.0 - self.damp) + self.stores[s] * self.damp;
                if store.abs() < 1e-20 { store = 0.0; }
                self.stores[s] = store;
                line.put(c, x + store * self.feedback);
                out += y;
            }
            for k in 0..self.allpasses.len() {
                let line = &mut self.allpasses[k];
                let b = line.read(c, self.allpass_lengths[k][c]);
                line.put(c, out + b * 0.5);
                out = b - out;
            }
            *w = out * 2.5;
        }
        self.combs.iter_mut().for_each(DelayLine::advance);
        self.allpasses.iter_mut().for_each(DelayLine::advance);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Running a mood
// ---------------------------------------------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq)]
struct Settings { amount: f64, tone: f64, space: f64, character: f64 }

const START: Settings = Settings { amount: 0.0, tone: 0.0, space: 1.0, character: 1.0 };

/// One sound mood with its memory, run on interleaved sound in place. Never allocates after `new`.
///
/// `amount` can be keyframed without clicks: it is smoothed over about 15 ms, and every block follows it: filters
/// glide from wide open (20 Hz, 20 kHz) to their place on a log scale, bells, gain, pitch, distortion, modulation,
/// noise and the room grow with it, the ringing tone with its square (so it dies away sooner than the muffle).
/// Below 0.25 the result also crossfades to the sound itself, and at 0 the sound is passed on untouched (bit for
/// bit) and the blocks are cleared.
pub struct SoundMoodProcessor {
    mood: SoundMood,
    recipe: Recipe,
    rate: f64,
    channels: usize,
    target: Settings,
    now: Settings,
    configured: bool,
    glide: f64,
    idle: bool,
    countdown: usize,
    /// Amount, tone and character the filters were last worked out for.
    computed: (f64, f64, f64),
    section_count: usize,
    sections: Vec<Section>,
    /// Channel by channel, every section's memory.
    memory: Vec<Memory>,
    shifter: Option<PitchShifter>,
    comb: Option<DelayLine>,
    ring: RingModulator,
    wobble: Sine,
    wobble_line: Option<DelayLine>,
    tremolo: Sine,
    noise: Noise,
    squelch: Squelch,
    bubbles: Bubbles,
    bubble_gate: EnvelopeFollower,
    reverb: Option<MoodReverb>,
    echo: Option<DelayLine>,
    tone: ToneGenerator,
    frame: Vec<f64>,
    wet: Vec<f64>,
    dry_frame: Vec<f64>,
    room: Vec<f64>,
}

impl SoundMoodProcessor {
    /// How often the filters are worked out again while settings move, in samples.
    pub const CONTROL_STEP: usize = 16;
    /// Below this amount the mood also crossfades to the sound itself.
    pub const BLEND: f64 = 0.25;

    pub fn new(mood: SoundMood, rate: f64, channels: usize) -> SoundMoodProcessor {
        let recipe = Recipe::of(mood);
        let sr = if rate > 0.0 { rate } else { 48_000.0 };
        let n = channels.max(1);
        let section_count = recipe.high_pass.len() + recipe.low_pass.len() + recipe.bells.len()
            + usize::from(recipe.low_shelf.is_some());
        let mut reverb = None;
        if recipe.reverb_mix > 0.0 {
            let mut r = MoodReverb::new(n, sr);
            r.set(recipe.reverb_size, recipe.reverb_damping, recipe.pre_delay_ms);
            reverb = Some(r);
        }
        SoundMoodProcessor {
            mood,
            recipe,
            rate: sr,
            channels: n,
            target: START,
            now: START,
            configured: false,
            glide: 1.0 - (-1.0 / (0.015 * sr)).exp(),
            idle: true,
            countdown: 0,
            computed: (f64::NAN, f64::NAN, f64::NAN),
            section_count,
            sections: vec![Section::IDENTITY; section_count],
            memory: vec![Memory::default(); (section_count * n).max(1)],
            shifter: (recipe.pitch != 0.0).then(|| PitchShifter::new(n, sr)),
            comb: (recipe.comb_ms > 0.0).then(|| DelayLine::new(n, recipe.comb_ms / 1000.0 + 0.01, sr)),
            ring: RingModulator { carrier: Sine::new(recipe.ring_frequency, sr, 0.0) },
            wobble: Sine::new(recipe.wobble_rate, sr, 0.75),
            wobble_line: (recipe.wobble_depth_ms > 0.0)
                .then(|| DelayLine::new(n, recipe.wobble_depth_ms * 2.2 / 1000.0 + 0.01, sr)),
            tremolo: Sine::new(recipe.tremolo_rate, sr, 0.0),
            noise: Noise::new(0x9E37_79B9),
            squelch: Squelch::new(sr),
            bubbles: Bubbles::new(sr),
            bubble_gate: EnvelopeFollower::new(0.01, 0.6, sr),
            reverb,
            echo: (recipe.echo_ms > 0.0).then(|| DelayLine::new(n, recipe.echo_ms / 1000.0 + 0.01, sr)),
            tone: ToneGenerator::new(recipe.ring_tone.map_or(1000.0, |t| t.0), sr, 0.02, 0.05),
            frame: vec![0.0; n],
            wet: vec![0.0; n],
            dry_frame: vec![0.0; n],
            room: vec![0.0; n],
        }
    }

    pub fn mood(&self) -> SoundMood { self.mood }

    /// The settings, in the order the effect saves them: amount 0…1, tone −1…1, space 0…2, character 0…2 (kept in
    /// range; a value that isn't a number counts as its default). The first call sets them at once; later ones are
    /// glided to.
    pub fn set(&mut self, amount: f64, tone: f64, space: f64, character: f64) {
        fn clamp(v: f64, lo: f64, hi: f64, d: f64) -> f64 { if v.is_finite() { v.max(lo).min(hi) } else { d } }
        self.target = Settings {
            amount: clamp(amount, 0.0, 1.0, 0.0),
            tone: clamp(tone, -1.0, 1.0, 0.0),
            space: clamp(space, 0.0, 2.0, 1.0),
            character: clamp(character, 0.0, 2.0, 1.0),
        };
        if !self.configured {
            self.now = self.target;
            self.configured = true;
        }
    }

    /// Forgets the sound so far (a seek), and jumps to the settings.
    pub fn reset(&mut self) {
        self.clear();
        if let Some(s) = &mut self.shifter { s.reset(); }
        if let Some(e) = &mut self.echo { e.reset(); }
        self.now = self.target;
    }

    /// Clears what is heard; the pitch shifter and the echo are left, as they keep listening while the mood is off.
    fn clear(&mut self) {
        self.memory.iter_mut().for_each(|m| *m = Memory::default());
        if let Some(c) = &mut self.comb { c.reset(); }
        if let Some(w) = &mut self.wobble_line { w.reset(); }
        if let Some(r) = &mut self.reverb { r.reset(); }
        self.ring.carrier.reset(0.0);
        self.wobble.reset(0.75);
        self.tremolo.reset(0.0);
        self.noise.reset();
        self.squelch.reset();
        self.bubbles.reset();
        self.bubble_gate.reset();
        self.tone.reset();
        self.computed = (f64::NAN, f64::NAN, f64::NAN);
        self.countdown = 0;
        self.idle = true;
    }

    /// Works the filters out for the settings now.
    fn compute_sections(&mut self) {
        let (d, t, k) = (self.now.amount, self.now.tone, self.now.character);
        self.computed = (d, t, k);
        let (shift, sr, r) = (2f64.powf(t), self.rate, &self.recipe);
        let mut s = 0;
        for &f in r.high_pass {
            let target = f * shift;
            let q = FLAT_Q + (r.high_pass_q - FLAT_Q) * d;
            self.sections[s] = Section::high_pass(20.0 * (target / 20.0).powf(d), q, sr);
            s += 1;
        }
        for (i, &f) in r.low_pass.iter().enumerate() {
            let open = 16_000f64.min(sr / 3.0);
            let target = (f * shift).min(open);
            let q = if i == 0 { FLAT_Q + (r.low_pass_q - FLAT_Q) * d } else { FLAT_Q };
            self.sections[s] = Section::low_pass(open * (target / open).powf(d), q, sr);
            s += 1;
        }
        for &(frequency, q, gain) in r.bells {
            self.sections[s] = Section::peak(frequency, q, gain * d * k.min(1.5), sr);
            s += 1;
        }
        if let Some((f, gain)) = r.low_shelf {
            self.sections[s] = Section::low_shelf(f, gain * d, sr);
        }
    }

    /// In place: `x` is interleaved, `channels` samples a frame. Channels past the ones the processor was made for
    /// are left as they are.
    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        if channels == 0 { return; }
        let n = channels.min(self.channels);
        let frames = x.len() / channels;
        if frames == 0 { return; }
        if self.idle && self.target.amount == 0.0 && self.now.amount == 0.0 {
            // Off: untouched, and the tone, space and character settle at once. The pitch shifter and the echo keep
            // listening, so turning the mood on later doesn't start from silence (or bring a sudden echo).
            self.now = self.target;
            if self.shifter.is_some() || self.echo.is_some() {
                let fb = (self.recipe.echo_feedback * self.now.space).min(0.9);
                let delay = self.recipe.echo_ms / 1000.0 * self.rate;
                for i in 0..frames {
                    for c in 0..n { self.frame[c] = x[i * channels + c] as f64; }
                    if let Some(s) = &mut self.shifter { s.prime(&self.frame[..n]); }
                    if let Some(echo) = &mut self.echo {
                        for c in 0..n {
                            let e = echo.read(c, delay);
                            echo.put(c, self.frame[c] + e * fb);
                        }
                        echo.advance();
                    }
                }
            }
            return;
        }
        self.idle = false;
        let r = self.recipe;
        let sr = self.rate;
        let glide = self.glide;
        for i in 0..frames {
            // Settings, smoothed every sample.
            let (now, target) = (&mut self.now, self.target);
            now.amount += (target.amount - now.amount) * glide;
            now.tone += (target.tone - now.tone) * glide;
            now.space += (target.space - now.space) * glide;
            now.character += (target.character - now.character) * glide;
            if (now.amount - target.amount).abs() < 1e-6 { now.amount = target.amount; }
            let (d, k, sp) = (now.amount, now.character, now.space);
            if self.countdown == 0 {
                if d != self.computed.0 || self.now.tone != self.computed.1 || k != self.computed.2 {
                    self.compute_sections();
                }
                self.countdown = Self::CONTROL_STEP;
            }
            self.countdown -= 1;

            let base = i * channels;
            for c in 0..n {
                self.dry_frame[c] = x[base + c] as f64;
                self.frame[c] = self.dry_frame[c];
            }
            let frame = &mut self.frame[..n];
            let dry_frame = &self.dry_frame[..n];

            // Pitch.
            if let Some(shifter) = &mut self.shifter {
                let semis = (r.pitch * k).clamp(-12.0, 12.0) * d;
                shifter.run(frame, 2f64.powf(semis / 12.0));
            }
            // Hiss while there is sound, and the squelch when it stops (filtered with the sound, below).
            if let Some(hiss) = r.hiss {
                let mono: f64 = dry_frame.iter().sum();
                let (open, burst) = self.squelch.run(mono / n as f64);
                let level = 10f64.powf(hiss / 20.0) * d * k;
                let burst = if r.squelch { burst * 0.25 * d * k.min(1.5) } else { 0.0 };
                let add = self.noise.next() * (level * open + burst);
                frame.iter_mut().for_each(|f| *f += add);
            }
            // Filters.
            if self.section_count > 0 {
                for (c, f) in frame.iter_mut().enumerate() {
                    let mut y = *f;
                    let memory = &mut self.memory[c * self.section_count..(c + 1) * self.section_count];
                    for (m, s) in memory.iter_mut().zip(&self.sections) { y = m.run(y, s); }
                    *f = y;
                }
            }
            // Comb: a short resonance (helmet, robot).
            if let Some(comb) = &mut self.comb {
                let g = (r.comb_feedback * k.min(1.6)).min(0.9) * d;
                let delay = r.comb_ms / 1000.0 * sr;
                for (c, f) in frame.iter_mut().enumerate() {
                    let y = *f + g * comb.read(c, delay);
                    comb.put(c, y);
                    *f = y * (1.0 - 0.5 * g);
                }
                comb.advance();
            }
            // Ring modulation.
            if r.ring_depth > 0.0 {
                let g = self.ring.gain((r.ring_depth * k).min(1.0) * d);
                frame.iter_mut().for_each(|f| *f *= g);
            }
            // Wobble: a delay that sways, so the pitch does.
            if let Some(line) = &mut self.wobble_line {
                let depth = r.wobble_depth_ms / 1000.0 * sr * k.min(2.0) * d;
                let delay = 1.0 + depth * (1.0 + self.wobble.next());
                for (c, &f) in frame.iter().enumerate() { line.put(c, f); }
                line.advance();
                for (c, f) in frame.iter_mut().enumerate() { *f = line.read(c, delay); }
            }
            // Tremolo.
            if r.tremolo_depth > 0.0 {
                let depth = (r.tremolo_depth * k).min(0.9) * d;
                let g = 1.0 - depth * 0.5 * (1.0 + self.tremolo.next());
                frame.iter_mut().for_each(|f| *f *= g);
            }
            // Distortion, mixed in with the amount. Soft clipping brings quiet sound up by drive / tanh(drive);
            // half of that (in dB) is taken back, so a crunchy mood isn't much louder.
            if r.drive > 0.0 {
                let drive = r.drive * k;
                let makeup = if drive > 1e-3 { 1.0 / (drive / drive.tanh()).sqrt() } else { 1.0 };
                frame.iter_mut().for_each(|f| *f += (soft_clip(*f, drive) * makeup - *f) * d);
            }
            // Level.
            if r.gain != 0.0 {
                let g = 10f64.powf(r.gain * d / 20.0);
                frame.iter_mut().for_each(|f| *f *= g);
            }
            // Bubbles while there is sound.
            if r.bubbles > 0.0 {
                let mono: f64 = dry_frame.iter().sum();
                let gate = (self.bubble_gate.run(mono / n as f64) * 20.0).min(1.0);
                let b = self.bubbles.next(r.bubbles * k) * 0.1 * d * gate;
                frame.iter_mut().for_each(|f| *f += b);
            }
            // The room: reverb and echo fed by the sound so far; the sound itself turned down for far moods.
            if self.reverb.is_some() || self.echo.is_some() {
                let dry = 1.0 + (r.dry - 1.0) * d;
                let wet = &mut self.wet[..n];
                wet.iter_mut().for_each(|w| *w = 0.0);
                if let Some(reverb) = &mut self.reverb {
                    let room = &mut self.room[..n];
                    reverb.run(frame, room);
                    let g = r.reverb_mix * sp * d;
                    for (w, &rm) in wet.iter_mut().zip(room.iter()) { *w += rm * g; }
                }
                if let Some(echo) = &mut self.echo {
                    let delay = r.echo_ms / 1000.0 * sr;
                    let g = r.echo_mix * sp * d;
                    let fb = (r.echo_feedback * sp).min(0.9);
                    for c in 0..n {
                        let e = echo.read(c, delay);
                        echo.put(c, frame[c] + e * fb);
                        wet[c] += e * g;
                    }
                    echo.advance();
                }
                for (f, &w) in frame.iter_mut().zip(wet.iter()) { *f = *f * dry + w; }
            }
            // The ringing in the ears: not muffled, and fading with the square of the amount.
            if let Some((_, level)) = r.ring_tone {
                let s = self.tone.next(10f64.powf(level / 20.0) * k * d * d);
                frame.iter_mut().for_each(|f| *f += s);
            }
            // Low amounts crossfade to the sound itself; at 0 it is the sound itself.
            let w = if d >= Self::BLEND { 1.0 } else { smooth(d / Self::BLEND) };
            for c in 0..n {
                let dry = dry_frame[c];
                let mut y = if w == 1.0 { frame[c] } else { dry + (frame[c] - dry) * w };
                if !y.is_finite() { y = 0.0; }
                x[base + c] = y as f32;
            }
        }
        if self.target.amount == 0.0 && self.now.amount == 0.0 { self.clear(); }
    }
}

#[inline(always)]
fn smooth(x: f64) -> f64 { x * x * (3.0 - 2.0 * x) }

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: f64 = 48_000.0;

    fn samples(seconds: f64) -> usize { (seconds * RATE) as usize }

    fn sine(frequency: f64, seconds: f64, amplitude: f64) -> Vec<f32> {
        (0..samples(seconds)).map(|i| (amplitude * (2.0 * PI * frequency * i as f64 / RATE).sin()) as f32).collect()
    }

    fn noise(seconds: f64, amplitude: f64) -> Vec<f32> {
        let mut n = Noise::new(7);
        (0..samples(seconds)).map(|_| (n.next() * amplitude) as f32).collect()
    }

    type Plan<'a> = Option<&'a dyn Fn(usize) -> (f64, f64, f64, f64)>;

    /// Runs a processor on `channels` copies of `input` in blocks of 512 frames, `settings(block)` before each, and
    /// gives each channel back separately.
    fn run(p: &mut SoundMoodProcessor, input: &[f32], channels: usize, settings: Plan) -> Vec<Vec<f32>> {
        let mut x: Vec<f32> = input.iter().flat_map(|&v| std::iter::repeat_n(v, channels)).collect();
        for (index, block) in x.chunks_mut(512 * channels).enumerate() {
            if let Some(settings) = settings {
                let s = settings(index);
                p.set(s.0, s.1, s.2, s.3);
            }
            p.process(block, channels);
        }
        (0..channels).map(|c| x.iter().skip(c).step_by(channels).copied().collect()).collect()
    }

    fn full(mood: SoundMood, amount: f64, tone: f64, space: f64, character: f64, channels: usize) -> SoundMoodProcessor {
        let mut p = SoundMoodProcessor::new(mood, RATE, channels);
        p.set(amount, tone, space, character);
        p
    }

    fn at(mood: SoundMood, amount: f64) -> SoundMoodProcessor { full(mood, amount, 0.0, 1.0, 1.0, 2) }

    /// The level (RMS) of a frequency in a stretch, by correlation.
    fn level(frequency: f64, x: &[f32]) -> f64 {
        let (mut re, mut im) = (0.0, 0.0);
        for (k, &v) in x.iter().enumerate() {
            let a = 2.0 * PI * frequency * k as f64 / RATE;
            re += v as f64 * a.cos();
            im += v as f64 * a.sin();
        }
        (re * re + im * im).sqrt() / x.len() as f64 * 2f64.sqrt()
    }

    fn db(x: f64) -> f64 { 20.0 * x.max(1e-12).log10() }

    /// How much a sine at `frequency` comes through a mood (dB), measured after it settles.
    fn response(mood: SoundMood, frequency: f64, tone: f64) -> f64 {
        let mut p = full(mood, 1.0, tone, 1.0, 1.0, 2);
        let out = run(&mut p, &sine(frequency, 0.6, 0.3), 2, None);
        db(level(frequency, &out[0][samples(0.3)..]) / (0.3 / 2f64.sqrt()))
    }

    fn close(a: f64, b: f64, accuracy: f64, what: &str) {
        assert!((a - b).abs() <= accuracy, "{what}: {a} vs {b}");
    }

    #[test]
    fn names_round_trip() {
        for mood in SoundMood::ALL {
            assert_eq!(SoundMood::from_name(mood.name()), Some(mood));
            assert!(!mood.title().is_empty() && !mood.summary().is_empty());
        }
        assert_eq!(SoundMood::from_name("behindWall"), Some(SoundMood::BehindWall));
        assert_eq!(SoundMood::from_name("spaceStation"), None);
        let titles: std::collections::HashSet<_> = SoundMood::ALL.iter().map(|m| m.title()).collect();
        assert_eq!(titles.len(), SoundMood::ALL.len());
    }

    #[test]
    fn every_mood_runs_a_second_of_stereo_without_nan() {
        let tone = sine(440.0, 1.0, 0.5);
        let hiss = noise(1.0, 0.5);
        for mood in SoundMood::ALL {
            for input in [&tone, &hiss] {
                let mut p = at(mood, 1.0);
                let out = run(&mut p, input, 2, None);
                assert!(out.iter().flatten().all(|v| v.is_finite()), "{mood:?}");
            }
        }
    }

    #[test]
    fn filters_match_the_cookbook() {
        let flat = Section::low_pass(1000.0, FLAT_Q, RATE);
        close(db(flat.magnitude(100.0, RATE)), 0.0, 0.1, "low pass, below");
        close(db(flat.magnitude(1000.0, RATE)), -3.0, 0.1, "low pass, cutoff");
        assert!(db(flat.magnitude(4000.0, RATE)) < -22.0);
        assert!(db(flat.magnitude(8000.0, RATE)) < -34.0);
        let resonant = Section::low_pass(1000.0, 4.0, RATE);
        close(db(resonant.magnitude(1000.0, RATE)), db(4.0), 0.2, "resonance");
        let bell = Section::peak(500.0, 2.0, 6.0, RATE);
        close(db(bell.magnitude(500.0, RATE)), 6.0, 0.05, "bell");
        close(db(bell.magnitude(8000.0, RATE)), 0.0, 0.2, "bell, away");
        let shelf = Section::low_shelf(200.0, 5.0, RATE);
        close(db(shelf.magnitude(20.0, RATE)), 5.0, 0.2, "shelf");
        close(db(shelf.magnitude(10_000.0, RATE)), 0.0, 0.1, "shelf, above");
    }

    #[test]
    fn muffled_moods_take_the_highs_away() {
        for mood in [SoundMood::BehindWall, SoundMood::Underwater, SoundMood::Muffled, SoundMood::EarRinging] {
            let (low, high) = (response(mood, 150.0, 0.0), response(mood, 5000.0, 0.0));
            assert!(low - high > 40.0, "{mood:?}: {low} vs {high}");
            assert!(low > -14.0, "{mood:?} keeps the lows");
        }
        assert!(response(SoundMood::NextRoom, 200.0, 0.0) - response(SoundMood::NextRoom, 6000.0, 0.0) > 20.0);
        assert!(response(SoundMood::FarAway, 600.0, 0.0) - response(SoundMood::FarAway, 8000.0, 0.0) > 15.0);
        assert!(response(SoundMood::BehindWall, 2000.0, 1.0) > response(SoundMood::BehindWall, 2000.0, -1.0) + 10.0);
    }

    #[test]
    fn devices_are_band_limited() {
        for mood in [SoundMood::PhoneCall, SoundMood::WalkieTalkie, SoundMood::Megaphone] {
            let mid = response(mood, 1500.0, 0.0);
            assert!(mid - response(mood, 80.0, 0.0) > 20.0, "{mood:?} cuts the lows");
            assert!(mid - response(mood, 10_000.0, 0.0) > 20.0, "{mood:?} cuts the highs");
        }
        assert!(response(SoundMood::SmallSpeaker, 2500.0, 0.0) - response(SoundMood::SmallSpeaker, 100.0, 0.0) > 20.0);
    }

    #[test]
    fn distortion_and_shapes() {
        close(soft_clip(1.0, 5.0), 1.0, 1e-12, "full scale stays");
        close(soft_clip(-1.0, 5.0), -1.0, 1e-12, "full scale stays");
        assert_eq!(soft_clip(0.3, 0.0), 0.3);
        assert!(soft_clip(0.3, 5.0) > 0.3);
        assert!(soft_clip(3.0, 5.0).abs() <= 1.01);
        let mut ring = RingModulator { carrier: Sine::new(100.0, RATE, 0.0) };
        assert_eq!(ring.gain(0.0), 1.0);
        let mut tone = ToneGenerator::new(3600.0, RATE, 0.01, 0.05);
        let mut peak: f64 = 0.0;
        for _ in 0..samples(0.2) { peak = peak.max(tone.next(0.5).abs()); }
        close(peak, 0.5, 0.01, "tone level");
        for _ in 0..samples(0.5) { tone.next(0.0); }
        close(tone.level, 0.0, 1e-4, "tone gone");
    }

    #[test]
    fn pitch_moods_move_the_pitch() {
        // The pitch by zero crossings (the two heads' crossfades smear a spectrum, not the crossings).
        fn pitch(out: &[f32]) -> f64 {
            let tail = &out[samples(0.3)..];
            let crossings = tail.windows(2).filter(|w| (w[0] < 0.0) != (w[1] < 0.0)).count();
            crossings as f64 / 2.0 / (tail.len() as f64 / RATE)
        }
        let base = 300.0;
        let input = sine(base, 1.0, 0.3);
        let shifted = |mood, amount| pitch(&run(&mut at(mood, amount), &input, 2, None)[0]);
        close(shifted(SoundMood::Chipmunk, 1.0), base * 2f64.powf(7.0 / 12.0), 15.0, "chipmunk");
        close(shifted(SoundMood::DeepVoice, 1.0), base * 2f64.powf(-6.0 / 12.0), 15.0, "deep voice");
        close(shifted(SoundMood::Chipmunk, 0.5), base * 2f64.powf(3.5 / 12.0), 15.0, "half a chipmunk");
    }

    #[test]
    fn ringing_is_a_tone_that_fades_with_the_square_of_the_amount() {
        let silence = vec![0.0; samples(0.5)];
        let loud = run(&mut at(SoundMood::EarRinging, 1.0), &silence, 2, None);
        close(db(level(3600.0, &loud[0][samples(0.2)..]) * 2f64.sqrt()), -16.0, 1.0, "ringing");
        let half = run(&mut at(SoundMood::EarRinging, 0.5), &silence, 2, None);
        close(db(level(3600.0, &half[0][samples(0.2)..]) * 2f64.sqrt()), -16.0 + db(0.25), 1.0, "half ringing");
        let none = run(&mut full(SoundMood::EarRinging, 1.0, 0.0, 1.0, 0.0, 2), &silence, 2, None);
        assert!(none[0].iter().all(|&v| v == 0.0));
    }

    #[test]
    fn walkie_talkie_hisses_only_while_there_is_sound_then_squelches() {
        let mut input = sine(1500.0, 0.6, 0.3);
        input.extend(std::iter::repeat_n(0.0, samples(0.8)));
        let out = &run(&mut at(SoundMood::WalkieTalkie, 1.0), &input, 2, None)[0];
        let rms = |a: f64, b: f64| {
            let s = &out[samples(a)..samples(b)];
            (s.iter().map(|&v| v as f64 * v as f64).sum::<f64>() / s.len() as f64).sqrt()
        };
        assert!(rms(0.3, 0.55) > rms(0.62, 0.72) * 3.0, "the sound");
        assert!(rms(0.8, 0.9) > 0.003, "the squelch");
        assert!(rms(1.1, 1.4) < 1e-4, "quiet after");
    }

    #[test]
    fn amount_zero_leaves_the_sound_untouched() {
        let input = noise(0.3, 0.5);
        for mood in SoundMood::ALL {
            let out = run(&mut full(mood, 0.0, 1.0, 2.0, 2.0, 2), &input, 2, None);
            assert_eq!(out[0], input, "{mood:?}");
            assert_eq!(out[1], input, "{mood:?}");
        }
        // Back to 0 after playing: untouched again once it has glided down.
        let twice: Vec<f32> = input.iter().chain(&input).copied().collect();
        let plan = |b: usize| if b < 10 { (1.0, 0.0, 1.0, 1.0) } else { (0.0, 0.0, 1.0, 1.0) };
        let out = run(&mut at(SoundMood::Underwater, 1.0), &twice, 2, Some(&plan));
        let back = samples(0.2) + input.len();
        assert_eq!(out[0][back..], twice[back..]);
    }

    #[test]
    fn amount_one_is_the_full_mood() {
        // Behind a wall at 1: 3 kHz all but gone; at 0.5 the cutoff sits about halfway (log) between.
        let at1 = response(SoundMood::BehindWall, 3000.0, 0.0);
        let out = run(&mut at(SoundMood::BehindWall, 0.5), &sine(3000.0, 0.6, 0.3), 2, None);
        let at05 = db(level(3000.0, &out[0][samples(0.3)..]) / (0.3 / 2f64.sqrt()));
        assert!(at1 < -30.0, "{at1}");
        assert!(at05 > at1 + 10.0, "{at05} vs {at1}");
        assert!(at05 < -2.0, "{at05}");
    }

    #[test]
    fn every_mood_stays_finite_and_bounded() {
        let input = noise(0.5, 0.9);
        for mood in SoundMood::ALL {
            for (space, character) in [(1.0, 1.0), (2.0, 2.0), (0.0, 0.0)] {
                let out = run(&mut full(mood, 1.0, 0.0, space, character, 1), &input, 1, None).remove(0);
                let peak = out.iter().fold(0.0f64, |m, &v| m.max((v as f64).abs()));
                assert!(out.iter().all(|v| v.is_finite()), "{mood:?}");
                assert!(peak < 3.0, "{mood:?} space {space} character {character}: {peak}");
                assert_ne!(out, input, "{mood:?} does something");
            }
        }
    }

    #[test]
    fn automating_the_amount_does_not_click() {
        // A low sine changes little from one sample to the next; turning a mood on or off at once (or a fast
        // keyframe) must not make a step much bigger than the mood itself makes when steady.
        let input = sine(220.0, 1.6, 0.3);
        fn max_step(x: &[f32], from: usize) -> f64 {
            x.windows(2).skip(from.max(1) - 1).fold(0.0, |m, w| m.max((w[1] as f64 - w[0] as f64).abs()))
        }
        let dry_step = max_step(&input, 0);
        let plan = |b: usize| match b {
            0..=19 => (0.0, 0.0, 1.0, 1.0),
            20..=59 => (1.0, 0.0, 1.0, 1.0),
            60..=89 => (0.0, 0.0, 1.0, 1.0),
            _ => (((b - 90) as f64 / 20.0).min(1.0), 0.0, 1.0, 1.0),
        };
        for mood in SoundMood::ALL {
            let steady = max_step(&run(&mut at(mood, 1.0), &input, 2, None)[0], samples(0.3));
            let out = run(&mut at(mood, 0.0), &input, 2, Some(&plan));
            let bound = steady.max(dry_step) * 1.6 + 0.01;
            let step = max_step(&out[0], 0);
            assert!(step < bound, "{mood:?}: {step}, steady {steady}");
        }
    }

    #[test]
    fn interleaved_channels_are_processed_alike_and_extra_ones_left_alone() {
        let input = noise(0.2, 0.5);
        let mut p = SoundMoodProcessor::new(SoundMood::Robot, RATE, 2);
        p.set(1.0, 0.0, 1.0, 1.0);
        let out = run(&mut p, &input, 3, None);
        assert_eq!(out[0], out[1]);
        assert_ne!(out[0], input);
        assert_eq!(out[2], input);
    }
}
