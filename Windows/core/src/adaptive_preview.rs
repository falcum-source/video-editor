//! The preview's "Automatic" quality, made adaptive, as in Core/Sources/EditorCore/AdaptivePreview.swift: the pure
//! decision part. The app feeds it the player's once-a-second playback numbers and the machine's conditions (heat,
//! power saving, memory warnings); this decides how much smaller than usual the preview draws, with room on both
//! sides so it doesn't switch back and forth. Times are seconds on any steady clock.

/// How hot the machine says it is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum DeviceHeat { #[default] Nominal, Fair, Serious, Critical }

/// One measurement of how smoothly the preview played, about a second long.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct PlaybackSample {
    /// Frames drawn per second over the measurement.
    pub frames_per_second: f64,
    /// The rate the player wants (the project's frame rate at normal speed); 0 when not known.
    pub target_frames_per_second: f64,
    /// Asked-for to ready, averaged over the measurement, in milliseconds.
    pub average_render_milliseconds: f64,
    /// The slowest frame of the measurement, in milliseconds.
    pub slowest_render_milliseconds: f64,
    /// Frames skipped so far: counted since the drawing was last swapped, so it can start again from 0.
    pub dropped_frames: i64,
    /// Frames drawn so far, counted the same way.
    pub frames_drawn: i64,
}

/// Why the level last changed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AdaptiveReason {
    /// It hasn't changed.
    #[default]
    None,
    /// Frames were skipped while playing.
    DroppedFrames,
    /// Frames took longer than a frame's time to draw.
    SlowFrames,
    /// It played calmly long enough to try a sharper picture.
    Recovered,
    /// The machine is hot (serious or critical).
    Heat,
    /// Power saving is on.
    LowPower,
    /// The system warned that memory is short.
    Memory,
    /// Heat, power saving or a memory warning is over.
    ConditionsEased,
}

#[derive(Clone, Debug, PartialEq)]
pub struct AdaptiveSettings {
    /// The size each level draws at, against the usual automatic size; level 0 is 1.
    pub scales: Vec<f64>,
    /// Seconds of struggling that lower a level.
    pub lower_after: f64,
    /// Seconds of calm playing that raise a level (to begin with).
    pub raise_after: f64,
    /// The longest that wait grows to.
    pub longest_raise_after: f64,
    /// A lowering this soon after a raise doubles the wait for the next raise.
    pub flap_window: f64,
    /// After a change, the measurements of this long are left out: they are partly of the size before.
    pub settle: f64,
    /// How long a memory warning holds the preview a level down.
    pub memory_hold: f64,
    /// Skipped frames a second that are let pass (a seek's or a cut's single skip).
    pub dropped_per_second_allowed: f64,
    /// Fewer frames a second than this share of the wanted rate is struggling.
    pub shortfall: f64,
    /// An average drawing time over this share of a frame's time is struggling.
    pub over_budget: f64,
    /// Raising waits for an average drawing time under this share of a frame's time: the level above draws about
    /// 1.8 times the pixels, so it needs that much room.
    pub headroom: f64,
}

impl Default for AdaptiveSettings {
    fn default() -> Self {
        AdaptiveSettings { scales: vec![1.0, 0.75, 0.5, 0.375], lower_after: 1.0, raise_after: 8.0, longest_raise_after: 64.0,
                           flap_window: 20.0, settle: 1.5, memory_hold: 30.0, dropped_per_second_allowed: 1.0, shortfall: 0.9,
                           over_budget: 1.0, headroom: 0.55 }
    }
}

/// Decides the automatic preview's level: 0 draws as usual, each level above draws smaller (`scale`). Lowered after
/// about a second of dropped or late frames, raised again one level at a time after a calm stretch, which grows each
/// time a raise had to be taken back soon. Heat, power saving and a memory warning set a lowest level of their own.
#[derive(Clone, Debug, PartialEq)]
pub struct AdaptivePreviewPolicy {
    pub settings: AdaptiveSettings,
    /// The level the measurements alone ask for.
    performance_level: usize,
    heat: DeviceHeat,
    low_power: bool,
    /// Until when a memory warning holds the level down.
    memory_held_until: Option<f64>,
    reason: AdaptiveReason,
    changed_at: Option<f64>,
    /// The wait for the next raise, grown by raises taken back soon.
    current_raise_after: f64,
    struggling: f64,
    calm: f64,
    settle_until: f64,
    last_sample_at: Option<f64>,
    last_dropped: i64,
    last_drawn: i64,
    last_raised_at: Option<f64>,
}

impl Default for AdaptivePreviewPolicy {
    fn default() -> Self { Self::new(AdaptiveSettings::default()) }
}

impl AdaptivePreviewPolicy {
    pub fn new(settings: AdaptiveSettings) -> AdaptivePreviewPolicy {
        AdaptivePreviewPolicy {
            current_raise_after: settings.raise_after, settings, performance_level: 0, heat: DeviceHeat::Nominal, low_power: false,
            memory_held_until: None, reason: AdaptiveReason::None, changed_at: None, struggling: 0.0, calm: 0.0,
            settle_until: f64::NEG_INFINITY, last_sample_at: None, last_dropped: 0, last_drawn: 0, last_raised_at: None,
        }
    }

    pub fn performance_level(&self) -> usize { self.performance_level }
    pub fn heat(&self) -> DeviceHeat { self.heat }
    pub fn low_power(&self) -> bool { self.low_power }
    pub fn memory_held_until(&self) -> Option<f64> { self.memory_held_until }
    /// Why the level last changed, and when (None: never).
    pub fn reason(&self) -> AdaptiveReason { self.reason }
    pub fn changed_at(&self) -> Option<f64> { self.changed_at }
    pub fn current_raise_after(&self) -> f64 { self.current_raise_after }

    /// The highest level there is.
    pub fn max_level(&self) -> usize { self.settings.scales.len().saturating_sub(1) }

    /// The lowest level the machine's conditions allow.
    pub fn floor_level(&self) -> usize {
        let mut floor = 0;
        if self.heat >= DeviceHeat::Serious { floor = floor.max(if self.heat == DeviceHeat::Critical { 2 } else { 1 }); }
        if self.low_power { floor = floor.max(1); }
        if self.memory_held_until.is_some() { floor = floor.max(1); }
        floor.min(self.max_level())
    }

    /// The level the preview draws at.
    pub fn level(&self) -> usize { self.max_level().min(self.performance_level.max(self.floor_level())) }

    /// The size it draws at, against the usual automatic size (1 at level 0).
    pub fn scale(&self) -> f64 { if self.settings.scales.is_empty() { 1.0 } else { self.settings.scales[self.level()] } }

    /// Background work (thumbnails, waveforms, analysis, render cache) should wait: the machine is hot.
    pub fn pauses_background_work(&self) -> bool { self.heat >= DeviceHeat::Serious }

    /// Playing started (at normal speed). Its first measurement is left out: the decoders are starting up.
    pub fn playback_started(&mut self, now: f64) {
        self.struggling = 0.0;
        self.calm = 0.0;
        self.last_sample_at = Some(now);
        self.settle_until = self.settle_until.max(now + self.settings.settle);
    }

    /// Playing stopped, or went to another speed: what was counted towards a change is forgotten.
    pub fn playback_stopped(&mut self) {
        self.struggling = 0.0;
        self.calm = 0.0;
        self.last_sample_at = None;
    }

    /// A measurement taken while playing at normal speed. True when the level changed.
    pub fn observe(&mut self, sample: &PlaybackSample, now: f64) -> bool {
        // The counters start again with a new drawing: what was skipped since is all new.
        let dropped = if sample.dropped_frames < self.last_dropped || sample.frames_drawn < self.last_drawn {
            sample.dropped_frames.max(0)
        } else {
            sample.dropped_frames - self.last_dropped
        };
        self.last_dropped = sample.dropped_frames;
        self.last_drawn = sample.frames_drawn;
        let interval = self.last_sample_at.map_or(1.0, |last| (now - last).clamp(0.25, 2.0));
        self.last_sample_at = Some(now);
        let expired = self.expire_memory_hold(now);

        if now < self.settle_until || sample.target_frames_per_second <= 0.0 || !sample.target_frames_per_second.is_finite() {
            return expired;
        }
        let budget = 1000.0 / sample.target_frames_per_second;
        let dropped_per_second = dropped as f64 / interval;
        let average = if sample.average_render_milliseconds.is_finite() { sample.average_render_milliseconds } else { 0.0 };
        let fps = if sample.frames_per_second.is_finite() { sample.frames_per_second } else { 0.0 };
        let dropping = dropped_per_second > self.settings.dropped_per_second_allowed
            || (fps > 0.0 && fps < sample.target_frames_per_second * self.settings.shortfall);
        let slow = average > budget * self.settings.over_budget;

        if dropping || slow {
            self.calm = 0.0;
            self.struggling += interval;
            // A little under the full second: measurements come about a second apart, never exactly.
            if self.struggling < self.settings.lower_after * 0.9 || self.level() >= self.max_level() { return expired; }
            self.struggling = 0.0;
            self.current_raise_after = match self.last_raised_at {
                Some(raised) if now - raised < self.settings.flap_window => (self.current_raise_after * 2.0).min(self.settings.longest_raise_after),
                _ => self.settings.raise_after,
            };
            self.last_raised_at = None;
            // From the level it draws at now, whatever held it there.
            let before = self.level();
            self.performance_level = self.max_level().min(before + 1);
            self.changed(before, if dropping { AdaptiveReason::DroppedFrames } else { AdaptiveReason::SlowFrames }, now);
            return true;
        }

        self.struggling = 0.0;
        let quiet = dropped == 0 && average < budget * self.settings.headroom
            && (fps <= 0.0 || fps >= sample.target_frames_per_second * 0.97);
        if !quiet { return expired; }
        self.calm += interval;
        // Only a level the measurements set is raised: under a floor, playing says nothing about the level above.
        if self.calm < self.current_raise_after * 0.95 || self.performance_level <= self.floor_level() { return expired; }
        self.calm = 0.0;
        let before = self.level();
        self.performance_level -= 1;
        self.last_raised_at = Some(now);
        self.changed(before, AdaptiveReason::Recovered, now);
        true
    }

    /// The machine's heat and power saving, whenever either may have changed. True when the level changed.
    pub fn set_conditions(&mut self, heat: DeviceHeat, low_power: bool, now: f64) -> bool {
        let before = self.level();
        let (hotter, saving_now) = (heat > self.heat, low_power && !self.low_power);
        self.heat = heat;
        self.low_power = low_power;
        self.expire_memory_hold(now);
        if self.level() == before { return false; }
        let reason = if self.level() < before { AdaptiveReason::ConditionsEased }
            else if hotter { AdaptiveReason::Heat }
            else if saving_now { AdaptiveReason::LowPower }
            else { AdaptiveReason::Heat };
        self.changed(before, reason, now);
        true
    }

    /// The system warned that memory is short: a level down for a while. True when the level changed.
    pub fn memory_warning(&mut self, now: f64) -> bool {
        let before = self.level();
        self.memory_held_until = Some(now + self.settings.memory_hold);
        if self.level() == before { return false; }
        self.changed(before, AdaptiveReason::Memory, now);
        true
    }

    /// Lets a memory warning's hold run out. True when the level changed.
    pub fn tick(&mut self, now: f64) -> bool { self.expire_memory_hold(now) }

    fn expire_memory_hold(&mut self, now: f64) -> bool {
        let Some(until) = self.memory_held_until else { return false };
        if now < until { return false; }
        let before = self.level();
        self.memory_held_until = None;
        if self.level() == before { return false; }
        self.changed(before, AdaptiveReason::ConditionsEased, now);
        true
    }

    fn changed(&mut self, before: usize, reason: AdaptiveReason, now: f64) {
        if self.level() == before { return; }
        self.reason = reason;
        self.changed_at = Some(now);
        self.struggling = 0.0;
        self.calm = 0.0;
        self.settle_until = now + self.settings.settle;
    }
}

/// How much memory the app's in-memory caches may take on a machine, in bytes: together near an eighth of it, as
/// decoding, the player and the compositor's own buffers need most of the rest.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CacheBudget {
    /// Decoded still pictures for the compositor.
    pub stills: u64,
    /// Decoded frames of animated pictures (GIFs…).
    pub animated_frames: u64,
    /// Drawn titles and captions.
    pub titles: u64,
    /// Drawn graphics (shapes, lower thirds…).
    pub graphics: u64,
    /// Timeline thumbnails.
    pub thumbnails: u64,
    /// Sound read for analysis (beats, sync, silence).
    pub analysis_audio: u64,
}

impl CacheBudget {
    pub fn total(&self) -> u64 { self.stills + self.animated_frames + self.titles + self.graphics + self.thumbnails + self.analysis_audio }

    /// The budget for a machine with this much memory.
    pub fn for_device(physical_memory: u64) -> CacheBudget {
        let mb = 1u64 << 20;
        // Below 2 GB counts as 2 GB, above 16 GB as 16 GB: the shares were chosen for 3–16 GB machines.
        let memory = physical_memory.clamp(2 << 30, 16 << 30);
        let share = |divisor: u64, least: u64, most: u64| (memory / divisor).clamp(least * mb, most * mb);
        CacheBudget { stills: share(24, 64, 384), animated_frames: share(48, 32, 192), titles: share(64, 32, 128),
                      graphics: share(96, 24, 96), thumbnails: share(96, 24, 96), analysis_audio: share(48, 48, 192) }
    }
}
