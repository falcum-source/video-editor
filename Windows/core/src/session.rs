//! The same JSON requests as the Swift `EditorSession` (Core/Sources/EditorSession), answered by the Rust rules.
//! Used by tests/agrees_with_swift.rs to send the same edits to both and compare what comes out.

use crate::color::{ColorGrade, ColorMatch, LutReference};
use crate::color_keyframes::ColorParameter;
use crate::easing::Easing;
use crate::keyframes::ClipProperty;
use crate::masks::{BlendMode, Mask, MaskParameter, MaskShape};
use crate::model::*;
use crate::bins::{MediaFlag, MediaLabel};
use crate::graphics::{GraphicParameter, ShapeKind};
use crate::time::{Time, TimeRange};
use crate::title::TitleContent;
use crate::{ClipClipboard, GraphicContent, MediaFilter, MediaSort};
use crate::{EditError, EffectPreset, History, MulticamSync, PlaceMode, SourceEditMode};
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Request {
    id: Option<i64>,
    op: String,
    /// `exportExchange`: which file for another editor ("fcpxml", "xmeml" or "edl").
    exchange_format: Option<String>,
    name: Option<String>,
    /// A sound mood's name, for setSoundMood; a microphone's, for setVoiceMic.
    mood: Option<String>,
    #[serde(rename = "voiceMic")]
    voice_mic: Option<String>,
    file: Option<String>,
    media: Option<Vec<MediaItem>>,
    #[serde(rename = "mediaID")]
    media_id: Option<Id>,
    #[serde(rename = "clipID")]
    clip_id: Option<Id>,
    #[serde(rename = "trackID")]
    track_id: Option<Id>,
    #[serde(rename = "markerID")]
    marker_id: Option<Id>,
    time: Option<Time>,
    start: Option<Time>,
    tolerance: Option<Time>,
    extra: Option<Vec<Time>>,
    ripple: Option<bool>,
    mode: Option<String>,
    speed: Option<f64>,
    clip: Option<Clip>,
    kind: Option<TrackKind>,
    muted: Option<bool>,
    hidden: Option<bool>,
    locked: Option<bool>,
    #[serde(rename = "syncLocked")]
    sync_locked: Option<bool>,
    by: Option<i64>,
    color: Option<MarkerColor>,
    transition: Option<Transition>,
    keys: Option<Vec<SpeedKey>>,
    preset: Option<SpeedRampPreset>,
    reversed: Option<bool>,
    quality: Option<SlowMotionQuality>,
    dynamic_range: Option<crate::hdr::ProjectDynamicRange>,
    tone_mapping: Option<crate::hdr::HdrToneMapping>,
    duration: Option<Time>,
    offset: Option<Time>,
    source_start: Option<Time>,
    #[serde(rename = "trackIDs")]
    track_ids: Option<Vec<Id>>,
    #[serde(rename = "videoTrackID")]
    video_track_id: Option<Id>,
    #[serde(rename = "audioTrackID")]
    audio_track_id: Option<Id>,
    fit_to_fill: Option<bool>,
    #[serde(rename = "clipIDs")]
    clip_ids: Option<Vec<Id>>,
    #[serde(rename = "sequenceID")]
    sequence_id: Option<Id>,
    #[serde(rename = "mediaIDs")]
    media_ids: Option<Vec<Id>>,
    sync: Option<String>,
    times: Option<Vec<Time>>,
    angle: Option<i64>,
    follows_video: Option<bool>,
    volume: Option<f64>,
    pan: Option<f64>,
    solo: Option<bool>,
    exclusive: Option<bool>,
    decibels: Option<f64>,
    effect_preset: Option<String>,

    // Groups, the clipboard, bins, transcript edits, scene cuts and graphics.
    video_tracks: Option<i64>,
    audio_tracks: Option<i64>,
    #[serde(rename = "itemIDs")]
    item_ids: Option<Vec<Id>>,
    #[serde(rename = "itemID")]
    item_id: Option<Id>,
    #[serde(rename = "binID")]
    bin_id: Option<Id>,
    #[serde(rename = "parentID")]
    parent_id: Option<Id>,
    bin_name: Option<String>,
    label: Option<MediaLabel>,
    rating: Option<i64>,
    flag: Option<MediaFlag>,
    notes: Option<String>,
    filter: Option<MediaFilter>,
    sort: Option<MediaSort>,
    range: Option<TimeRange>,
    ranges: Option<Vec<TimeRange>>,
    names: Option<Vec<String>>,
    shape_kind: Option<ShapeKind>,
    graphic: Option<GraphicContent>,
    #[serde(rename = "shapeID")]
    shape_id: Option<Id>,
    shape_parameter: Option<GraphicParameter>,
    alignment: Option<String>,
    linked_sound: Option<bool>,
    attributes: Option<crate::ClipAttributes>,
    streams: Option<crate::audio_streams::AudioStreamLayout>,
    audio_stream: Option<i64>,
    #[serde(rename = "clipEnabled")]
    clip_enabled: Option<bool>,
    #[serde(rename = "atStart")]
    at_start: Option<bool>,
    #[serde(rename = "clipLabel")]
    clip_label: Option<String>,
    // The mixer's routing (mix.rs): a submix, where something goes (None: the master), a send, its level and
    // pre-fader switch, a strip ("master", "track" with `trackID`, "submix" with `submixID`).
    #[serde(rename = "submixID")]
    submix_id: Option<Id>,
    output: Option<Id>,
    #[serde(rename = "sendID")]
    send_id: Option<Id>,
    level: Option<f64>,
    pre_fader: Option<bool>,
    strip: Option<String>,
    /// A pass of a strip's fader or pan automation, for `setMixAutomation`.
    points: Option<Vec<AutomationPoint>>,
    // `autoCensor` (censor.rs): a transcript used for every media file, the clean-up rules, the sound for every
    // swear word found, the bleep's pitch, the replacement's samples, and whether censors whose word is gone go too.
    transcript: Option<crate::transcript::Transcript>,
    cleanup: Option<crate::censor::CaptionCleanup>,
    censor_sound: Option<crate::censor::CensorSound>,
    pitch: Option<f64>,
    samples: Option<Vec<f64>>,
    remove_previous: Option<bool>,
    /// `autoReframe` (reframe.rs): the subject's boxes in the clip's media time, and how calm the moves are.
    subject: Option<Vec<SubjectSample>>,
    smoothness: Option<f64>,
    zoom: Option<f64>,
    /// `highlights` (highlights.rs): a recording's signals (for `mediaID`), how cues count and highlights are
    /// picked, and what to make of them ("markers", "subclips" or "assemble"; `name` and a crossfade of `duration`).
    highlight_signals: Option<crate::highlights::HighlightSignals>,
    highlight_weights: Option<crate::highlights::HighlightWeights>,
    highlight_settings: Option<crate::highlights::HighlightSettings>,
    highlight_action: Option<String>,
    template: Option<crate::templates::GraphicTemplate>,
    options: Option<crate::templates::TemplateOptions>,
    nest: Option<bool>,
    // A clip's look: effects, keyframes, masks, titles and colour.
    #[serde(rename = "effectID")]
    effect_id: Option<Id>,
    #[serde(rename = "maskID")]
    mask_id: Option<Id>,
    effect_kind: Option<String>,
    key: Option<String>,
    value: Option<f64>,
    index: Option<i64>,
    enabled: Option<bool>,
    on: Option<bool>,
    easing: Option<Easing>,
    property: Option<ClipProperty>,
    /// A mask's or the colour's parameter, by name (each op reads it as its own kind).
    parameter: Option<String>,
    shape: Option<MaskShape>,
    blend_mode: Option<BlendMode>,
    mask: Option<Mask>,
    title: Option<TitleContent>,
    lut: Option<LutReference>,
    grade: Option<ColorGrade>,
    color_match: Option<ColorMatch>,
    // The keyframe graph (keyframe_graph_edits.rs).
    keyframed: Option<crate::keyframe_graph_edits::KeyframedProperty>,
    target: Option<crate::keyframe_graph_edits::KeyframedProperty>,
    interpolation: Option<crate::keyframe_graph::KeyframeInterpolation>,
    side: Option<crate::keyframe_graph::KeyframeHandleSide>,
    handle_time: Option<Time>,
    influence: Option<f64>,
    break_handles: Option<bool>,
    point: Option<crate::keyframe_graph::PathPoint>,
    /// For `applyMusicRemix`: the plan worked out and how its joins are crossfaded.
    plan: Option<crate::music_remix::MusicRemixPlan>,
    crossfade: Option<crate::music_remix::MusicRemixCrossfade>,
    /// Captions: words heard, how they are cut and look, keeping each caption's look, who speaks, and translations
    /// (in the order of `clipIDs`) with their language (`name`).
    caption_words: Option<Vec<crate::captions::TranscribedWord>>,
    caption_style: Option<crate::captions::CaptionStyle>,
    /// A ready-made caption look by its id, when `caption_style` isn't given.
    caption_preset: Option<String>,
    keep_looks: Option<bool>,
    speaker: Option<i64>,
    translations: Option<Vec<String>>,
    spatial: Option<crate::keyframe_graph::SpatialInterpolation>,
    // For `lumetri`: a colour and the frame's shape.
    rgb: Option<Vec<f64>>,
    /// Colours sampled in the picture (pickSecondary), each red, green, blue.
    colors: Option<Vec<Vec<f64>>>,
    /// A frame's statistics for Auto (autoTone), in place of measuring `colors`.
    color_stats: Option<crate::auto_tone::FrameColorStats>,
    /// Entries a side of an exported colour table (exportLUT).
    lut_size: Option<usize>,
    aspect: Option<f64>,
    // Project settings (settings_change.rs).
    width: Option<i64>,
    height: Option<i64>,
    frame_rate: Option<crate::time::FrameRate>,
}

#[derive(Deserialize)]
struct AutomationPoint {
    time: Time,
    value: f64,
}

pub struct Session {
    history: History,
    /// The nested sequence being edited (`openSequence`): edits work on its tracks, as in the iPad app.
    open: Option<Id>,
    /// What `copy` and `cut` put aside, for `paste`.
    clipboard: Option<ClipClipboard>,
}

impl Default for Session {
    fn default() -> Self { Session { history: History::new(Project::new("Untitled")), open: None, clipboard: None } }
}

const MISSING: &str = "A value the request needs is missing.";

/// One box of a followed subject, as `autoReframe` takes it.
#[derive(Clone, Deserialize)]
struct SubjectSample {
    time: Time,
    #[serde(rename = "box")]
    b: crate::tracking::PictureBox,
}

fn need<T>(v: Option<T>) -> Result<T, String> { v.ok_or_else(|| MISSING.to_string()) }
fn edit<T>(r: Result<T, EditError>) -> Result<T, String> { r.map_err(|e| e.to_string()) }

/// The mixer strip a request names.
fn mix_strip(r: &Request) -> Result<crate::mix::MixStrip, String> {
    use crate::mix::MixStrip;
    match r.strip.as_deref() {
        Some("master") => Ok(MixStrip::Master),
        Some("track") => Ok(MixStrip::Track(need(r.track_id)?)),
        Some("submix") => Ok(MixStrip::Submix(need(r.submix_id)?)),
        _ => Err(MISSING.to_string()),
    }
}

fn mix_automation_parameter(r: &Request) -> Result<crate::mix::MixAutomation, String> {
    let name = need(r.parameter.clone())?;
    crate::mix::MixAutomation::from_raw(&name).ok_or_else(|| format!("Unknown request: parameter {name}"))
}

/// What edits work on: the open nested sequence's tracks in place of the timeline's, or the project.
fn view(h: &History, open: Option<Id>) -> Project {
    open.and_then(|id| h.project().focused(id)).unwrap_or_else(|| h.project().clone())
}

/// One undo step, made inside the open nested sequence when there is one.
fn perform<T>(h: &mut History, open: Option<Id>, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>)
    -> Result<T, EditError> {
    let Some(open) = open else { return h.perform(name, change) };
    h.perform(name, |root| {
        let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
        let result = change(&mut inside)?;
        root.absorb(inside);
        Ok(result)
    })
}

/// `perform` for edits with errors of their own (bins, graphics).
fn perform_any<T, E: From<EditError> + std::fmt::Display>(h: &mut History, open: Option<Id>, name: &str,
    change: impl FnOnce(&mut Project) -> Result<T, E>) -> Result<T, String> {
    let result = match open {
        None => h.perform(name, change),
        Some(open) => h.perform(name, |root| {
            let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
            let result = change(&mut inside)?;
            root.absorb(inside);
            Ok(result)
        }),
    };
    result.map_err(|e: E| e.to_string())
}

fn source_edit_mode(name: Option<&str>) -> Result<SourceEditMode, String> {
    match name {
        None | Some("insert") => Ok(SourceEditMode::Insert),
        Some("overwrite") => Ok(SourceEditMode::Overwrite),
        Some(other) => Err(format!("Unknown request: mode {other}")),
    }
}

fn place_mode(name: Option<&str>) -> Result<PlaceMode, String> {
    match name {
        None | Some("nearestFree") => Ok(PlaceMode::NearestFree),
        Some("ripple") => Ok(PlaceMode::Ripple),
        Some("overwrite") => Ok(PlaceMode::Overwrite),
        Some(m) => Err(format!("Unknown request: mode {m}")),
    }
}

impl Session {
    pub fn project(&self) -> &Project { self.history.project() }

    /// One request line in, one answer line out.
    pub fn handle(&mut self, line: &str) -> String {
        let request: Request = match serde_json::from_str(line) {
            Ok(r) => r,
            Err(e) => return json!({"ok": false, "error": format!("Unreadable request: {e}")}).to_string(),
        };
        let id = request.id;
        let mut answer = match self.run(request) {
            Ok(v) => v,
            Err(e) => json!({"ok": false, "error": e}),
        };
        if let Some(id) = id { answer["id"] = json!(id); }
        answer.to_string()
    }

    fn run(&mut self, r: Request) -> Result<Value, String> {
        let mut out = json!({"ok": true});
        let mut changes = true;
        let open = self.open;
        let h = &mut self.history;
        match r.op.as_str() {
            "state" => {}
            "new" => {
                self.history = History::new(Project::new(r.name.as_deref().unwrap_or("Untitled")));
                self.open = None;
                self.clipboard = None;
            }
            "open" => { self.history = History::new(Project::decode(&need(r.file)?)?); self.open = None; }
            "save" => { out["file"] = json!(h.project().encode()); changes = false; }
            // The project as a file for another editor (exchange/): its text and what it couldn't carry.
            "exportExchange" => {
                let name = need(r.exchange_format)?;
                let format = crate::exchange::ExchangeFormat::ALL.into_iter().find(|f| f.raw() == name)
                    .ok_or_else(|| format!("Unknown request: exchangeFormat {name}"))?;
                let result = crate::exchange::export(h.project(), format, &Default::default());
                out["file"] = json!(result.text());
                out["warnings"] = json!(result.warnings);
                changes = false;
            }
            "addMedia" => {
                let items = need(r.media)?;
                let place = r.time;
                perform(h, open, "Add media", |p| {
                    p.media.extend(items.iter().cloned());
                    if let Some(t) = place { p.place_all(&items, t); }
                    Ok(())
                }).ok();
            }
            "place" => {
                let (id, time) = (need(r.media_id)?, need(r.time)?);
                let streams = r.streams;
                let clip = perform(h, open, "Add clip", |p| {
                    let item = p.media_item(id).cloned().ok_or(EditError::NoSuchMedia)?;
                    let track = p.track_for(item.kind).ok_or(EditError::TrackLocked)?;
                    p.match_first_video(&item);
                    p.insert_streams(id, track, time, PlaceMode::NearestFree, true, streams)
                });
                out["clipID"] = json!(edit(clip)?.id);
            }
            "move" => {
                let mode = place_mode(r.mode.as_deref())?;
                let (c, t, s) = (need(r.clip_id)?, need(r.track_id)?, need(r.start)?);
                out["clipID"] = json!(edit(perform(h, open, "Move", |p| p.move_clip(c, t, s, mode)))?.id);
            }
            "trimStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Trim", |p| p.trim_start(c, t)))?; }
            "trimEdgeAlone" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                let at_start = r.at_start.unwrap_or(true);
                edit(perform(h, open, "Split edit", |p| p.trim_edge_alone(c, at_start, t)))?;
            }
            "trimEnd" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                let ripple = r.ripple.unwrap_or(false);
                edit(perform(h, open, "Trim", |p| p.trim_end(c, t, ripple)))?;
            }
            "split" => {
                let cut = h.project().settings.frame_rate.snap(need(r.time)?);
                let inside = r.clip_id.and_then(|id| view(h, open).clip(id).cloned()).filter(|c| cut > c.start && cut < c.end()).map(|c| c.id);
                if let Some(id) = inside {
                    out["clipID"] = json!(edit(perform(h, open, "Split", |p| p.split(id, cut)))?.1);
                } else {
                    perform(h, open, "Split", |p| { p.split_all(cut); Ok(()) }).ok();
                }
            }
            "remove" => {
                let ripple = r.ripple.unwrap_or(false);
                let c = need(r.clip_id)?;
                edit(perform(h, open, if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove(c, ripple)))?;
            }
            "duplicate" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(perform(h, open, "Duplicate", |p| p.duplicate(c)))?.id); }
            "detachAudio" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(perform(h, open, "Detach audio", |p| p.detach_audio(c)))?.id); }
            "unlink" => { let c = need(r.clip_id)?; edit(perform(h, open, "Unlink", |p| p.unlink(c)))?; }
            "setSpeed" => {
                let (c, s) = (need(r.clip_id)?, need(r.speed)?);
                if !s.is_finite() { return Err(EditError::OutOfRange.to_string()); }
                edit(perform(h, open, "Change speed", |p| p.set_speed(c, s)))?;
            }
            "setClip" => {
                let new = need(r.clip)?;
                let name = r.name.unwrap_or_else(|| "Adjust".into());
                edit(perform(h, open, &name, |p| p.adjust(new.id, |c| *c = new.clone())))?;
            }
            "setTransition" => {
                let c = need(r.clip_id)?;
                let name = if r.transition.is_none() { "Remove transition" } else { "Transition" };
                edit(perform(h, open, name, |p| p.set_transition(c, r.transition)))?;
            }
            "addTrack" => {
                let kind = need(r.kind)?;
                perform(h, open, if kind == TrackKind::Video { "Add video track" } else { "Add audio track" }, |p| { p.add_track(kind); Ok(()) }).ok();
            }
            "removeTrack" => { let t = need(r.track_id)?; edit(perform(h, open, "Remove track", |p| p.remove_track(t)))?; }
            "moveTrack" => { let (t, by) = (need(r.track_id)?, need(r.by)?); edit(perform(h, open, "Move track", |p| p.move_track(t, by)))?; }
            "setTrack" => {
                let id = need(r.track_id)?;
                let i = view(h, open).tracks.iter().position(|t| t.id == id).ok_or(EditError::NoSuchTrack.to_string())?;
                perform(h, open, "Track", |p| {
                    let t = &mut p.tracks[i];
                    if let Some(v) = r.muted { t.muted = v }
                    if let Some(v) = r.hidden { t.hidden = v }
                    if let Some(v) = r.locked { t.locked = v }
                    if let Some(v) = r.sync_locked { t.sync_locked = v }
                    if let Some(n) = r.name.filter(|n| !n.is_empty()) { t.name = n }
                    Ok(())
                }).ok();
            }
            "addMarker" => {
                let time = need(r.time)?;
                let name = r.name.unwrap_or_default();
                let color = r.color.unwrap_or(MarkerColor::Blue);
                perform(h, open, "Add marker", |p| { p.add_marker(time, &name, color); Ok(()) }).ok();
            }
            "updateMarker" => {
                let id = need(r.marker_id)?;
                perform(h, open, "Marker", |p| {
                    p.update_marker(id, |m| {
                        if let Some(n) = r.name { m.name = n }
                        if let Some(c) = r.color { m.color = c }
                        if let Some(t) = r.time { m.time = t }
                    });
                    Ok(())
                }).ok();
            }
            "removeMarker" => { let id = need(r.marker_id)?; perform(h, open, "Delete marker", |p| { p.remove_marker(id); Ok(()) }).ok(); }

            // Time remapping.
            "setSpeedRamp" => {
                let (c, keys) = (need(r.clip_id)?, need(r.keys)?);
                edit(perform(h, open, if keys.is_empty() { "Remove speed ramp" } else { "Speed ramp" }, |p| p.set_speed_ramp(c, &keys)))?;
            }
            "clearSpeedRamp" => { let c = need(r.clip_id)?; edit(perform(h, open, "Remove speed ramp", |p| p.clear_speed_ramp(c)))?; }
            "speedRampPreset" => {
                let (c, preset) = (need(r.clip_id)?, need(r.preset)?);
                edit(perform(h, open, preset.title(), |p| p.apply_speed_ramp_preset(preset, c, r.time)))?;
            }
            "setReversed" => {
                let (c, on) = (need(r.clip_id)?, need(r.reversed)?);
                edit(perform(h, open, if on { "Reverse" } else { "Play forwards" }, |p| p.set_reversed(c, on)))?;
            }
            // HDR: the project's dynamic range, a clip's tone mapping, and what would be suggested and drawn.
            "setDynamicRange" => {
                let range = need(r.dynamic_range)?;
                edit(perform(h, open, if range.is_hdr() { "Make project HDR" } else { "Make project SDR" }, |p| { p.set_dynamic_range(range); Ok(()) }))?;
            }
            "setToneMapping" => {
                let c = need(r.clip_id)?;
                edit(perform(h, open, "Tone mapping", |p| p.set_tone_mapping(r.tone_mapping, c)))?;
            }
            "hdrState" => {
                use crate::hdr::{ColorPipeline, ProjectDynamicRange as R, TransferFunction as T};
                let p = view(h, open);
                let suggested = match p.suggested_dynamic_range(p.settings.dynamic_range, p.settings.dynamic_range_chosen) {
                    None => 0.0, Some(R::Sdr) => 1.0, Some(R::Hlg) => 2.0, Some(R::Pq) => 3.0,
                };
                let pipeline = match p.color_pipeline(p.settings.dynamic_range) {
                    ColorPipeline::Sdr => 0.0, ColorPipeline::SdrToneMapped => 1.0, ColorPipeline::Hdr(T::Hlg) => 2.0,
                    ColorPipeline::Hdr(T::Pq) => 3.0, ColorPipeline::Hdr(T::Sdr) => 4.0,
                };
                out["values"] = json!([suggested, pipeline, p.has_hdr_clips() as i64 as f64]);
                changes = false;
            }
            "setSlowMotionQuality" => {
                let (c, q) = (need(r.clip_id)?, need(r.quality)?);
                edit(perform(h, open, "Slow motion", |p| p.set_slow_motion_quality(c, q)))?;
            }
            "freezeFrame" => {
                let (time, duration) = (need(r.time)?, need(r.duration)?);
                out["clipID"] = json!(edit(perform(h, open, "Freeze frame", |p| p.freeze_frame(time, duration, r.clip_id)))?.id);
            }

            // Trim tools.
            "roll" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Roll edit", |p| p.roll(c, t)))?; }
            "slip" => {
                let c = need(r.clip_id)?;
                match (r.offset, r.source_start) {
                    (Some(o), _) => edit(perform(h, open, "Slip", |p| p.slip(c, o)))?,
                    (None, s) => { let s = need(s)?; edit(perform(h, open, "Slip", |p| p.slip_to_source_start(c, s)))? }
                };
            }
            "slide" => {
                let c = need(r.clip_id)?;
                match (r.offset, r.start) {
                    (Some(o), _) => edit(perform(h, open, "Slide", |p| p.slide(c, o)))?,
                    (None, s) => { let s = need(s)?; edit(perform(h, open, "Slide", |p| p.slide_to_start(c, s)))? }
                };
            }
            "rippleTrimStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Ripple trim", |p| p.ripple_trim_start(c, t)))?; }
            "rippleTrimEnd" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Ripple trim", |p| p.ripple_trim_end(c, t)))?; }

            // In and out marks.
            "setInPoint" => { perform(h, open, "Mark in", |p| { p.set_in_point(r.time); Ok(()) }).ok(); }
            "setOutPoint" => { perform(h, open, "Mark out", |p| { p.set_out_point(r.time); Ok(()) }).ok(); }
            "clearInOut" => { perform(h, open, "Clear in and out", |p| { p.clear_in_out(); Ok(()) }).ok(); }
            "markClip" => { let c = need(r.clip_id)?; edit(perform(h, open, "Mark clip", |p| p.mark_clip(c)))?; }
            "lift" => { let ts = r.track_ids; edit(perform(h, open, "Lift", |p| p.lift(ts.as_deref())))?; }
            "extract" => { let ts = r.track_ids; edit(perform(h, open, "Extract", |p| p.extract(ts.as_deref())))?; }
            "setSourceIn" => { let m = need(r.media_id)?; edit(perform(h, open, "Mark source in", |p| p.set_source_in(m, r.time)))?; }
            "setSourceOut" => { let m = need(r.media_id)?; edit(perform(h, open, "Mark source out", |p| p.set_source_out(m, r.time)))?; }
            "clearSourceMarks" => {
                let m = need(r.media_id)?;
                perform(h, open, "Clear source marks", |p| { p.clear_source_marks(m); Ok(()) }).ok();
            }
            "sourceEdit" => {
                // A three-point edit: insert, overwrite or fit to fill. An empty project takes the video's rate and
                // size first, as when media is placed.
                let m = need(r.media_id)?;
                let mode = match r.mode.as_deref() {
                    None | Some("insert") => SourceEditMode::Insert,
                    Some("overwrite") => SourceEditMode::Overwrite,
                    Some(other) => return Err(format!("Unknown request: mode {other}")),
                };
                let fit = r.fit_to_fill.unwrap_or(false);
                let playhead = r.time.unwrap_or(Time::ZERO);
                let name = if fit { "Fit to fill" } else { mode.title() };
                let placed = edit(perform(h, open, name, |p| {
                    if let Some(item) = p.media_item(m).cloned() { p.match_first_video(&item); }
                    p.source_edit(m, mode, playhead, r.video_track_id, r.audio_track_id, fit)
                }))?;
                if let Some(first) = placed.first() { out["clipID"] = json!(first.id); }
            }

            // Nested sequences, adjustment layers and multicam (nesting.rs, multicam.rs).
            "openSequence" => {
                let id = need(r.sequence_id)?;
                if h.project().nested_sequence(id).is_none() { return Err(EditError::NoSuchSequence.to_string()); }
                self.open = Some(id);
            }
            "closeSequence" => self.open = None,
            "insertAdjustmentLayer" => {
                let mode = place_mode(r.mode.as_deref())?;
                let (time, track) = (need(r.time)?, need(r.track_id)?);
                let duration = r.duration.unwrap_or(Project::STILL_DURATION);
                out["clipID"] = json!(edit(perform(h, open, "Add adjustment layer", |p| p.insert_adjustment_layer(time, duration, track, mode)))?.id);
            }
            "nest" => {
                let ids = need(r.clip_ids)?;
                out["clipID"] = json!(edit(perform(h, open, "Nest", |p| p.nest(&ids, r.name.as_deref())))?);
            }
            "unnest" => {
                let c = need(r.clip_id)?;
                if let Some(first) = edit(perform(h, open, "Unnest", |p| p.unnest(c)))?.first() { out["clipID"] = json!(first); }
            }
            "createMulticam" => {
                let ids = need(r.media_ids)?;
                let sync = match r.sync.as_deref() {
                    None | Some("start") => MulticamSync::Start,
                    Some("timecode") => MulticamSync::Timecode(need(r.times)?),
                    Some("syncPoints") => MulticamSync::SyncPoints(need(r.times)?),
                    Some(other) => return Err(format!("Unknown request: sync {other}")),
                };
                out["sequenceID"] = json!(edit(perform(h, open, "Create multicam", |p| p.create_multicam(&ids, &sync, r.name.as_deref())))?);
            }
            "switchAngle" => {
                let (c, angle, time) = (need(r.clip_id)?, need(r.angle)?, need(r.time)?);
                out["clipID"] = json!(edit(perform(h, open, "Switch angle", |p| p.switch_angle(c, angle, time)))?);
            }
            "setMulticamAudio" => {
                let (id, angle) = (need(r.sequence_id)?, need(r.angle)?);
                let follows = r.follows_video.unwrap_or(false);
                edit(perform(h, open, "Multicam sound", |p| p.set_multicam_audio(id, angle, follows)))?;
            }

            // Effect presets (effects.rs).
            "applyEffectPreset" => {
                let preset = EffectPreset::built_in_named(&need(r.effect_preset)?).ok_or(EditError::OutOfRange.to_string())?;
                let c = need(r.clip_id)?;
                let time = r.time.unwrap_or(Time::ZERO);
                edit(perform(h, open, preset.name, |p| p.apply_effect_preset(&preset, c, time)))?;
            }

            // Effects (effects.rs).
            "addEffect" => {
                let (c, kind) = (need(r.clip_id)?, need(r.effect_kind)?);
                out["effectID"] = json!(edit(perform(h, open, "Add effect", |p| p.add_effect(&kind, c)))?.id);
            }
            "removeEffect" => {
                let (c, e) = (need(r.clip_id)?, need(r.effect_id)?);
                edit(perform(h, open, "Remove effect", |p| p.remove_effect(e, c)))?;
            }
            "moveEffect" => {
                let (c, e, i) = (need(r.clip_id)?, need(r.effect_id)?, need(r.index)?);
                edit(perform(h, open, "Move effect", |p| p.move_effect(e, c, i)))?;
            }
            "setEffectEnabled" => {
                let (c, e, on) = (need(r.clip_id)?, need(r.effect_id)?, need(r.enabled)?);
                edit(perform(h, open, if on { "Turn on effect" } else { "Turn off effect" }, |p| p.set_effect_enabled(e, c, on)))?;
            }
            "setEffectParameter" => {
                let (c, e, key, v) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.value)?);
                edit(perform(h, open, "Effect setting", |p| p.set_effect_parameter(&key, e, c, v, r.time)))?;
            }
            "setEffectKeyframing" => {
                let (c, e, key, on, t) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.on)?, need(r.time)?);
                edit(perform(h, open, "Keyframes", |p| p.set_effect_keyframing(on, &key, e, c, t)))?;
            }
            "setEffectKeyframeEasing" => {
                let (c, e, key, easing, t) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.easing)?, need(r.time)?);
                edit(perform(h, open, "Keyframe easing", |p| p.set_effect_keyframe_easing(easing, &key, e, c, t)))?;
            }
            "removeEffectKeyframe" => {
                let (c, e, key, t) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.time)?);
                edit(perform(h, open, "Remove keyframe", |p| p.remove_effect_keyframe(&key, e, c, t)))?;
            }

            // Audio effects (audio_effects.rs).
            "addAudioEffect" => {
                let (c, kind) = (need(r.clip_id)?, need(r.effect_kind)?);
                out["effectID"] = json!(edit(perform(h, open, "Add audio effect", |p| p.add_audio_effect(&kind, c)))?.id);
            }
            "removeAudioEffect" => {
                let (c, e) = (need(r.clip_id)?, need(r.effect_id)?);
                edit(perform(h, open, "Remove audio effect", |p| p.remove_audio_effect(e, c)))?;
            }
            "moveAudioEffect" => {
                let (c, e, i) = (need(r.clip_id)?, need(r.effect_id)?, need(r.index)?);
                edit(perform(h, open, "Move audio effect", |p| p.move_audio_effect(e, c, i)))?;
            }
            "setAudioEffectEnabled" => {
                let (c, e, on) = (need(r.clip_id)?, need(r.effect_id)?, need(r.enabled)?);
                edit(perform(h, open, if on { "Turn on audio effect" } else { "Turn off audio effect" }, |p| p.set_audio_effect_enabled(e, c, on)))?;
            }
            "setAudioEffectParameter" => {
                let (c, e, key, v) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.value)?);
                edit(perform(h, open, "Audio effect setting", |p| p.set_audio_effect_parameter(&key, e, c, v, r.time)))?;
            }
            "setSoundMood" => {
                let (c, e, mood) = (need(r.clip_id)?, need(r.effect_id)?, need(r.mood)?);
                edit(perform(h, open, "Sound mood", |p| p.set_sound_mood(&mood, e, c)))?;
            }
            "setVoiceMic" => {
                let (c, e, mic) = (need(r.clip_id)?, need(r.effect_id)?, need(r.voice_mic)?);
                edit(perform(h, open, "Microphone", |p| p.set_voice_mic(&mic, e, c)))?;
            }
            "setAudioEffectKeyframing" => {
                let (c, e, key, on, t) = (need(r.clip_id)?, need(r.effect_id)?, need(r.key)?, need(r.on)?, need(r.time)?);
                edit(perform(h, open, "Keyframes", |p| p.set_audio_effect_keyframing(on, &key, e, c, t)))?;
            }

            // A clip's own keyframes (keyframes.rs).
            "setKeyframe" => {
                let (c, prop, t, v) = (need(r.clip_id)?, need(r.property)?, need(r.time)?, need(r.value)?);
                let easing = r.easing.unwrap_or(Easing::Linear);
                edit(perform(h, open, "Keyframe", |p| p.set_keyframe(prop, c, t, v, easing)))?;
            }
            "setKeyframeEasing" => {
                let (c, prop, t, easing) = (need(r.clip_id)?, need(r.property)?, need(r.time)?, need(r.easing)?);
                edit(perform(h, open, "Keyframe easing", |p| p.set_keyframe_easing(prop, c, t, easing)))?;
            }
            "removeKeyframe" => {
                let (c, prop, t) = (need(r.clip_id)?, need(r.property)?, need(r.time)?);
                edit(perform(h, open, "Remove keyframe", |p| p.remove_keyframe(prop, c, t)))?;
            }
            "clearKeyframes" => {
                let (c, prop) = (need(r.clip_id)?, need(r.property)?);
                edit(perform(h, open, "Clear keyframes", |p| p.clear_keyframes(prop, c)))?;
            }

            // Blend modes and masks (masks.rs).
            "setBlendMode" => {
                let (c, mode) = (need(r.clip_id)?, need(r.blend_mode)?);
                edit(perform(h, open, "Blend mode", |p| p.set_blend_mode(mode, c)))?;
            }
            "addMask" => {
                let (c, shape) = (need(r.clip_id)?, need(r.shape)?);
                out["maskID"] = json!(edit(perform(h, open, "Add mask", |p| p.add_mask(shape, c)))?.id);
            }
            "removeMask" => {
                let (c, m) = (need(r.clip_id)?, need(r.mask_id)?);
                edit(perform(h, open, "Remove mask", |p| p.remove_mask(m, c)))?;
            }
            "updateMask" => {
                let (c, m, new) = (need(r.clip_id)?, need(r.mask_id)?, need(r.mask)?);
                edit(perform(h, open, "Mask", |p| p.update_mask(m, c, |mask| *mask = new.clone())))?;
            }
            "setMaskParameter" => {
                let (c, m, param, v) = (need(r.clip_id)?, need(r.mask_id)?, mask_parameter(&r.parameter)?, need(r.value)?);
                edit(perform(h, open, "Mask", |p| p.set_mask_parameter(param, m, c, v, r.time)))?;
            }
            "setMaskKeyframe" => {
                let (c, m, param, t, v) = (need(r.clip_id)?, need(r.mask_id)?, mask_parameter(&r.parameter)?, need(r.time)?, need(r.value)?);
                let easing = r.easing.unwrap_or(Easing::Linear);
                edit(perform(h, open, "Keyframe", |p| p.set_mask_keyframe(param, m, c, t, v, easing)))?;
            }
            "setMaskKeyframeEasing" => {
                let (c, m, param, t, easing) = (need(r.clip_id)?, need(r.mask_id)?, mask_parameter(&r.parameter)?, need(r.time)?, need(r.easing)?);
                edit(perform(h, open, "Keyframe easing", |p| p.set_mask_keyframe_easing(easing, param, m, c, t)))?;
            }
            "removeMaskKeyframe" => {
                let (c, m, param, t) = (need(r.clip_id)?, need(r.mask_id)?, mask_parameter(&r.parameter)?, need(r.time)?);
                edit(perform(h, open, "Remove keyframe", |p| p.remove_mask_keyframe(param, m, c, t)))?;
            }
            "clearMaskKeyframes" => {
                let (c, m, param) = (need(r.clip_id)?, need(r.mask_id)?, mask_parameter(&r.parameter)?);
                edit(perform(h, open, "Clear keyframes", |p| p.clear_mask_keyframes(param, m, c)))?;
            }

            // Titles (title.rs).
            "insertTitle" => {
                let mode = place_mode(r.mode.as_deref())?;
                let (track, time) = (need(r.track_id)?, need(r.time)?);
                let content = r.title.unwrap_or_default();
                let duration = r.duration.unwrap_or(Project::STILL_DURATION);
                out["clipID"] = json!(edit(perform(h, open, "Add title", |p| p.insert_title(&content, track, time, duration, mode)))?.id);
            }
            "setTitle" => {
                let (c, content) = (need(r.clip_id)?, need(r.title)?);
                edit(perform(h, open, "Edit title", |p| p.set_title(c, &content)))?;
            }

            // Colour (color.rs).
            "setLUT" => {
                let c = need(r.clip_id)?;
                let name = if r.lut.is_some() { "Look" } else { "Remove look" };
                edit(perform(h, open, name, |p| p.set_lut(r.lut.as_ref(), c)))?;
            }
            "setLUTIntensity" => {
                let (c, v) = (need(r.clip_id)?, need(r.value)?);
                edit(perform(h, open, "Look intensity", |p| p.set_lut_intensity(v, c, r.time)))?;
            }
            "setLUTIntensityKeyframing" => {
                let (c, on, t) = (need(r.clip_id)?, need(r.on)?, need(r.time)?);
                edit(perform(h, open, "Keyframes", |p| p.set_lut_intensity_keyframing(on, c, t)))?;
            }
            "setLUTIntensityKeyframeEasing" => {
                let (c, easing, t) = (need(r.clip_id)?, need(r.easing)?, need(r.time)?);
                edit(perform(h, open, "Keyframe easing", |p| p.set_lut_intensity_keyframe_easing(easing, c, t)))?;
            }
            "removeLUTIntensityKeyframe" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                edit(perform(h, open, "Remove keyframe", |p| p.remove_lut_intensity_keyframe(c, t)))?;
            }
            // Colour keyframes (color_keyframes.rs).
            "setColorValue" => {
                let (c, v, p) = (need(r.clip_id)?, need(r.value)?, color_parameter(&r.parameter)?);
                edit(perform(h, open, p.title(), |pr| pr.set_color_value(p, v, c, r.time)))?;
            }
            "setColorKeyframing" => {
                let (c, on, t, p) = (need(r.clip_id)?, need(r.on)?, need(r.time)?, color_parameter(&r.parameter)?);
                edit(perform(h, open, "Keyframes", |pr| pr.set_color_keyframing(p, on, c, t)))?;
            }
            "setColorKeyframeEasing" => {
                let (c, easing, t, p) = (need(r.clip_id)?, need(r.easing)?, need(r.time)?, color_parameter(&r.parameter)?);
                edit(perform(h, open, "Keyframe easing", |pr| pr.set_color_keyframe_easing(p, easing, c, t)))?;
            }
            "removeColorKeyframe" => {
                let (c, t, p) = (need(r.clip_id)?, need(r.time)?, color_parameter(&r.parameter)?);
                edit(perform(h, open, "Remove keyframe", |pr| pr.remove_color_keyframe(p, c, t)))?;
            }
            "colorAt" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                let project = view(h, open);
                let clip = project.clip(c).ok_or_else(|| EditError::NoSuchClip.to_string())?;
                let color = clip.color_adjustment().at(clip.source_time(t));
                out["values"] = json!(ColorParameter::ALL.map(|p| p.value(&color)));
                changes = false;
            }
            "setGrade" => {
                let (c, grade) = (need(r.clip_id)?, need(r.grade)?);
                edit(perform(h, open, "Grade", |p| p.set_grade(&grade, c)))?;
            }
            "setColorMatch" => {
                let c = need(r.clip_id)?;
                let name = if r.color_match.is_some() { "Match colour" } else { "Remove colour match" };
                edit(perform(h, open, name, |p| p.set_color_match(r.color_match.as_ref(), c)))?;
            }

            // Project settings and links (settings_change.rs).
            "changeSettings" => {
                let size = r.width.zip(r.height);
                // On the whole project even while a nested sequence is open: every timeline moves to the new frames.
                edit(h.perform("Project settings", |p| p.change_settings(size, r.frame_rate)))?;
            }
            "link" => { let ids = need(r.clip_ids)?; edit(perform(h, open, "Link", |p| p.link(&ids)))?; }

            // The keyframe graph and the motion path (keyframe_graph_edits.rs).
            "moveKeyframes" => {
                let (c, k, times) = (need(r.clip_id)?, need(r.keyframed)?, need(r.times)?);
                let (offset, delta) = (r.offset.unwrap_or(Time::ZERO), r.value.unwrap_or(0.0));
                edit(perform(h, open, "Move keyframes", |p| p.move_keyframes(&k, c, &times, offset, delta)))?;
            }
            "setKeyframeInterpolation" => {
                let (c, k, times, kind) = (need(r.clip_id)?, need(r.keyframed)?, need(r.times)?, need(r.interpolation)?);
                edit(perform(h, open, "Keyframe interpolation", |p| p.set_keyframe_interpolation(kind, &k, c, &times)))?;
            }
            "setKeyframeHandle" => {
                let (c, k, time, side) = (need(r.clip_id)?, need(r.keyframed)?, need(r.time)?, need(r.side)?);
                let breaking = r.break_handles.unwrap_or(false);
                if let Some(handle_time) = r.handle_time {
                    let value = need(r.value)?;
                    edit(perform(h, open, "Keyframe handle", |p| p.set_keyframe_handle_to(&k, c, time, side, handle_time, value, breaking)))?;
                } else {
                    let (speed, influence) = (need(r.speed)?, need(r.influence)?);
                    edit(perform(h, open, "Keyframe handle", |p| p.set_keyframe_handle(&k, c, time, side, speed, influence, breaking)))?;
                }
            }
            "copyPasteKeyframes" => {
                let (c, k, times, time) = (need(r.clip_id)?, need(r.keyframed)?, need(r.times)?, need(r.time)?);
                let target = r.target.unwrap_or_else(|| k.clone());
                edit(perform(h, open, "Paste keyframes", |p| {
                    let board = p.copy_keyframes(&k, c, &times)?;
                    p.paste_keyframes(&board, &target, c, time)
                }))?;
            }
            "setMotionPath" => {
                let (c, on) = (need(r.clip_id)?, need(r.on)?);
                edit(perform(h, open, if on { "Motion path" } else { "Remove motion path" }, |p| p.set_motion_path(on, c)))?;
            }
            "setSpatialInterpolation" => {
                let (c, kind, times) = (need(r.clip_id)?, need(r.spatial)?, need(r.times)?);
                edit(perform(h, open, "Spatial interpolation", |p| p.set_spatial_interpolation(kind, c, &times)))?;
            }
            "setMotionPathTangent" => {
                let (c, time, side, point) = (need(r.clip_id)?, need(r.time)?, need(r.side)?, need(r.point)?);
                let breaking = r.break_handles.unwrap_or(false);
                edit(perform(h, open, "Motion path tangent", |p| p.set_motion_path_tangent(c, time, side, point, breaking)))?;
            }
            "moveMotionPathPoint" => {
                let (c, time, point) = (need(r.clip_id)?, need(r.time)?, need(r.point)?);
                edit(perform(h, open, "Move path point", |p| p.move_motion_path_point(c, time, point)))?;
            }
            "setMotionPathRoving" => {
                let (c, on) = (need(r.clip_id)?, need(r.on)?);
                let times = r.times.clone();
                edit(perform(h, open, "Roving", |p| p.set_motion_path_roving(on, c, times.as_deref())))?;
            }

            // The Lumetri tone, creative section and vignette on one colour (color.rs), for checks.
            "lumetri" => {
                let (grade, rgb, point) = (need(r.grade)?.active(), need(r.rgb)?, need(r.point)?);
                if rgb.len() != 3 { return Err(EditError::OutOfRange.to_string()); }
                let c = [rgb[0], rgb[1], rgb[2]];
                let toned = grade.tone.apply(c);
                let creative = grade.creative.apply(toned);
                let aspect = r.aspect.unwrap_or(16.0 / 9.0);
                let strength = grade.vignette.strength(point.x, point.y, aspect);
                let v = grade.vignette.apply(creative, point.x, point.y, aspect);
                let mut values = vec![toned[0], toned[1], toned[2], creative[0], creative[1], creative[2], strength, v[0], v[1], v[2]];
                // The curves and the HSL secondary on the same colour.
                values.extend(grade.curves.apply(c));
                if let Some(first) = grade.secondaries.first() {
                    // The first one's key, then all of them in order.
                    let mut keyed = c;
                    for s in grade.secondaries.iter().filter(|s| !s.is_identity()) { keyed = s.apply(keyed); }
                    values.push(first.mask(c));
                    values.extend(keyed);
                }
                out["values"] = json!(values);
                changes = false;
            }
            // A clip's colour as a table (color_export.rs): its numbers, for checks.
            "exportLUT" => {
                let project = view(h, open);
                let clip = project.clip(need(r.clip_id)?).ok_or_else(|| EditError::NoSuchClip.to_string())?;
                let color = clip.color_adjustment();
                let table = color.lut.as_ref().and_then(|l| l.built_in_look()).map(|look| look.cube(crate::color_export::CubeTable::BUILT_IN_SIZE));
                let source = r.time.map(|t| clip.source_time(t));
                let lut = color.exported_lut(r.lut_size.unwrap_or(3), table.as_ref(), source, None);
                out["values"] = json!(lut.values.iter().map(|&v| v as f64).collect::<Vec<_>>());
                changes = false;
            }
            // Auto in the Basic correction (auto_tone.rs).
            "autoTone" => {
                use crate::auto_tone::{AutoTone, FrameColorStats};
                let stats = match r.color_stats.clone() { Some(s) => s, None => FrameColorStats::measure(&sampled(&need(r.colors.clone())?)) };
                let t = AutoTone::suggest(&stats, 0.42);
                let mut values = vec![t.exposure, t.contrast, t.whites, t.blacks, t.temperature, t.tint];
                for c in [stats.shadows, stats.midtones, stats.highlights] { values.extend(c); }
                values.extend([0.005, 0.1, 0.5, 0.9, 0.995].map(|s| stats.luma_at_share(s).unwrap_or(-1.0)));
                out["values"] = json!(values);
                changes = false;
            }
            "applyAutoTone" => {
                use crate::auto_tone::{AutoTone, FrameColorStats};
                let c = need(r.clip_id)?;
                let t = AutoTone::suggest(&FrameColorStats::measure(&sampled(&need(r.colors.clone())?)), 0.42);
                edit(perform(h, open, "Auto colour", |p| p.apply_auto_tone(&t, c, r.time)))?;
            }
            "pickSecondary" => {
                let samples = sampled(&need(r.colors.clone())?);
                let base = r.grade.as_ref().and_then(|g| g.secondary()).unwrap_or_default();
                out["values"] = match base.picked(&samples) {
                    Some(s) => json!([s.hue, s.hue_range, s.saturation_low, s.saturation_high, s.luma_low, s.luma_high]),
                    None => json!([]),
                };
                changes = false;
            }

            // The mixer (mixer.rs).
            "setTrackVolume" => {
                let (t, v) = (need(r.track_id)?, need(r.volume)?);
                edit(perform(h, open, "Track volume", |p| p.set_track_volume(t, v)))?;
            }
            "setTrackPan" => { let (t, v) = (need(r.track_id)?, need(r.pan)?); edit(perform(h, open, "Pan", |p| p.set_track_pan(t, v)))?; }
            "setTrackMuted" => {
                let (t, m) = (need(r.track_id)?, need(r.muted)?);
                edit(perform(h, open, if m { "Mute track" } else { "Unmute track" }, |p| p.set_track_muted(t, m)))?;
            }
            "setTrackSolo" => {
                let (t, solo) = (need(r.track_id)?, need(r.solo)?);
                let exclusive = r.exclusive.unwrap_or(false);
                edit(perform(h, open, if solo { "Solo track" } else { "Unsolo track" }, |p| p.set_track_solo(t, solo, exclusive)))?;
            }
            "setMasterVolume" => { let v = need(r.volume)?; edit(perform(h, open, "Master volume", |p| p.set_master_volume(v)))?; }
            "changeClipGain" => {
                let (c, db) = (need(r.clip_id)?, need(r.decibels)?);
                edit(perform(h, open, "Clip gain", |p| p.change_clip_gain(c, db)))?;
            }

            // Groups and several clips at once (groups.rs).
            "group" => {
                let ids = need(r.clip_ids)?;
                out["itemID"] = json!(edit(perform(h, open, "Group", |p| p.group(&ids)))?);
            }
            "ungroup" => { let ids = need(r.clip_ids)?; edit(perform(h, open, "Ungroup", |p| p.ungroup(&ids)))?; }
            "moveClips" => {
                let (ids, by, mode) = (need(r.clip_ids)?, need(r.offset)?, place_mode(r.mode.as_deref())?);
                let (v, a) = (r.video_tracks.unwrap_or(0), r.audio_tracks.unwrap_or(0));
                out["clipIDs"] = json!(edit(perform(h, open, "Move", |p| p.move_clips(&ids, by, v, a, mode)))?);
            }
            "removeClips" => {
                let (ids, ripple) = (need(r.clip_ids)?, r.ripple.unwrap_or(false));
                edit(perform(h, open, if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove_clips(&ids, ripple)))?;
            }
            "moveGrouped" => {
                let (c, t, s, mode) = (need(r.clip_id)?, need(r.track_id)?, need(r.start)?, place_mode(r.mode.as_deref())?);
                out["clipID"] = json!(edit(perform(h, open, "Move", |p| p.move_grouped(c, t, s, mode)))?.id);
            }
            "trimGroupStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Trim", |p| p.trim_group_start(c, t)))?; }
            "trimGroupEnd" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Trim", |p| p.trim_group_end(c, t)))?; }

            // The clipboard (clipboard.rs): `copy` and `cut` keep the clips for `paste`.
            "copy" => {
                self.clipboard = Some(edit(view(h, open).copy_clips(&need(r.clip_ids)?))?);
                changes = false;
            }
            "cut" => {
                let (ids, ripple) = (need(r.clip_ids)?, r.ripple.unwrap_or(false));
                let board = edit(view(h, open).copy_clips(&ids))?;
                edit(perform(h, open, "Cut", |p| p.remove_clips(&ids, ripple)))?;
                self.clipboard = Some(board);
            }
            "paste" => {
                let board = self.clipboard.clone().ok_or(EditError::NothingToPaste.to_string())?;
                let mode = place_mode(Some(r.mode.as_deref().unwrap_or("overwrite")))?;
                let time = need(r.time)?;
                let name = if mode == PlaceMode::Ripple { "Paste insert" } else { "Paste" };
                out["clipIDs"] = json!(edit(perform(h, open, name, |p| p.paste(&board, time, r.video_track_id, r.audio_track_id, mode)))?);
            }
            "duplicateClips" => {
                let (ids, start) = (need(r.clip_ids)?, need(r.start)?);
                let mode = place_mode(Some(r.mode.as_deref().unwrap_or("overwrite")))?;
                let (v, a) = (r.video_tracks.unwrap_or(0), r.audio_tracks.unwrap_or(0));
                out["clipIDs"] = json!(edit(perform(h, open, "Duplicate", |p| p.duplicate_clips(&ids, start, v, a, mode)))?);
            }

            "pasteAttributes" => {
                let board = self.clipboard.clone().ok_or(EditError::NothingToPaste.to_string())?;
                let (ids, a) = (need(r.clip_ids)?, need(r.attributes)?);
                edit(perform(h, open, "Paste attributes", |p| p.paste_attributes(a, &board, &ids)))?;
            }
            "removeAttributes" => {
                let (ids, a) = (need(r.clip_ids)?, need(r.attributes)?);
                edit(perform(h, open, "Remove attributes", |p| p.remove_attributes(a, &ids)))?;
            }

            // The Project panel (bins.rs): the whole project's, so never inside the open nested sequence.
            "addBin" => {
                let name = r.name.unwrap_or_default();
                out["itemID"] = json!(perform_any(h, None, "New bin", |p| p.add_bin(&name, r.parent_id))?);
            }
            "moveBin" => { let b = need(r.bin_id)?; perform_any(h, None, "Move bin", |p| p.move_bin(b, r.parent_id))?; }
            "removeBin" => { let b = need(r.bin_id)?; perform_any(h, None, "Delete bin", |p| p.remove_bin(b))?; }
            "moveToBin" => { let ids = need(r.item_ids)?; perform_any(h, None, "Move to bin", |p| p.move_to_bin(&ids, r.bin_id))?; }
            "renamePanelItem" => {
                let (id, name) = (need(r.item_id)?, need(r.name)?);
                perform_any(h, None, "Rename", |p| p.rename_panel_item(id, &name))?;
            }
            "setLabel" => { let ids = need(r.item_ids)?; perform_any(h, None, "Label", |p| p.set_label(r.label, &ids))?; }
            "setRating" => {
                let (ids, stars) = (need(r.item_ids)?, need(r.rating)?);
                perform_any(h, None, "Rating", |p| p.set_rating(stars, &ids))?;
            }
            "setFlag" => { let (ids, flag) = (need(r.item_ids)?, need(r.flag)?); perform_any(h, None, "Flag", |p| p.set_flag(flag, &ids))?; }
            "setNotes" => { let (id, notes) = (need(r.item_id)?, need(r.notes)?); perform_any(h, None, "Notes", |p| p.set_notes(&notes, id))?; }
            "makeSubclip" => {
                let id = need(r.item_id)?;
                let name = r.name.unwrap_or_default();
                out["itemID"] = json!(perform_any(h, None, "Make subclip", |p| p.make_subclip(id, r.range, &name, r.bin_id, None))?);
            }
            "makeSubclips" => {
                let (id, ranges, names) = (need(r.media_id)?, need(r.ranges)?, r.names.unwrap_or_default());
                let (bin, subclips) = perform_any(h, None, "Make subclips", |p| p.make_subclips(id, &ranges, &names, r.bin_name.as_deref(), None))?;
                out["itemID"] = json!(bin);
                out["itemIDs"] = json!(subclips);
            }
            "setSubclipRange" => {
                let (id, range) = (need(r.item_id)?, need(r.range)?);
                perform_any(h, None, "Subclip range", |p| p.set_subclip_range(id, range))?;
            }
            "removePanelItems" => {
                let ids = need(r.item_ids)?;
                let gone = perform_any(h, None, "Remove from project", |p| p.remove_panel_items(&ids))?;
                out["itemIDs"] = json!(gone.iter().map(|m| m.id).collect::<Vec<_>>());
            }
            "addSmartBin" => {
                let filter = need(r.filter)?;
                let name = r.name.unwrap_or_default();
                let sort = r.sort.unwrap_or_default();
                out["itemID"] = json!(perform_any(h, None, "New smart bin", |p| p.add_smart_bin(&name, filter, sort, r.parent_id))?);
            }
            "updateSmartBin" => {
                let (b, filter) = (need(r.bin_id)?, need(r.filter)?);
                perform_any(h, None, "Smart bin", |p| p.update_smart_bin(b, filter, r.sort))?;
            }
            "removeUnusedMedia" => {
                let gone = h.perform("Remove unused media", |p| Ok::<_, EditError>(p.remove_unused_media())).unwrap_or_default();
                out["itemIDs"] = json!(gone.iter().map(|m| m.id).collect::<Vec<_>>());
            }
            "insertItem" => {
                let (id, t, time, mode) = (need(r.item_id)?, need(r.track_id)?, need(r.time)?, place_mode(r.mode.as_deref())?);
                out["clipID"] = json!(perform_any(h, open, "Add clip", |p| p.insert_item(id, t, time, mode, true))?.id);
            }
            "sourceEditItem" => {
                let id = need(r.item_id)?;
                let mode = source_edit_mode(r.mode.as_deref())?;
                let fit = r.fit_to_fill.unwrap_or(false);
                let playhead = r.time.unwrap_or(Time::ZERO);
                let placed = perform_any(h, open, if fit { "Fit to fill" } else { mode.title() }, |p| {
                    p.source_edit_item(id, r.range, mode, playhead, r.video_track_id, r.audio_track_id, fit)
                })?;
                if let Some(first) = placed.first() { out["clipID"] = json!(first.id); }
            }

            // Text-based editing, silence removal and scene cuts (transcript.rs).
            "extractRanges" | "liftRanges" | "removeSilences" => {
                let ranges = need(r.ranges)?;
                let ts = r.track_ids;
                let cuts = match r.op.as_str() {
                    "extractRanges" => edit(perform(h, open, "Delete words", |p| p.extract_ranges(&ranges, ts.as_deref())))?,
                    "liftRanges" => edit(perform(h, open, "Lift words", |p| p.lift_ranges(&ranges, ts.as_deref())))?,
                    _ => edit(perform(h, open, "Remove silence", |p| p.remove_silences(&ranges, ts.as_deref())))?,
                };
                out["ranges"] = json!(cuts);
            }
            "insertSourceRange" => {
                let (m, range, mode) = (need(r.media_id)?, need(r.range)?, source_edit_mode(r.mode.as_deref())?);
                let playhead = r.time.unwrap_or(Time::ZERO);
                let placed = edit(perform(h, open, mode.title(), |p| {
                    p.insert_source_range(m, range, mode, playhead, r.video_track_id, r.audio_track_id)
                }))?;
                if let Some(first) = placed.first() { out["clipID"] = json!(first.id); }
            }
            "splitAtSceneCuts" => {
                let (c, cuts) = (need(r.clip_id)?, need(r.times)?);
                out["clipIDs"] = json!(edit(perform(h, open, "Split at scene cuts", |p| p.split_at_scene_cuts(c, &cuts)))?);
            }
            "addSceneMarkers" => {
                let (c, cuts) = (need(r.clip_id)?, need(r.times)?);
                let color = r.color.unwrap_or(MarkerColor::Orange);
                edit(perform(h, open, "Scene markers", |p| p.add_scene_markers(c, &cuts, color)))?;
            }

            // Replace with clip (replace.rs).
            "replaceClipMedia" => {
                let (c, m) = (need(r.clip_id)?, need(r.media_id)?);
                let alignment = match r.alignment.as_deref() {
                    None | Some("sourceIn") => crate::ReplaceAlignment::SourceIn,
                    Some("sameSourceTime") => crate::ReplaceAlignment::SameSourceTime,
                    Some("match") => crate::ReplaceAlignment::Match { source_time: need(r.source_start)?, timeline_time: need(r.time)? },
                    Some(other) => return Err(format!("Unknown request: alignment {other}")),
                };
                let linked = r.linked_sound.unwrap_or(true);
                out["clipIDs"] = json!(edit(perform(h, open, "Replace with clip", |p| p.replace_clip_media(c, m, alignment, linked)))?);
            }
            "replaceMediaEverywhere" => {
                let ids = need(r.media_ids)?;
                if ids.len() != 2 { return Err(MISSING.into()); }
                let report = edit(perform(h, open, "Replace media", |p| p.replace_media_everywhere(ids[0], ids[1])))?;
                out["clipIDs"] = json!(report.replaced);
                out["itemIDs"] = json!(report.skipped);
            }

            // Graphics (graphics.rs).
            // Enable, name and label (clip_appearance.rs).
            "setClipEnabled" => {
                let (c, on) = (need(r.clip_id)?, need(r.clip_enabled)?);
                edit(perform(h, open, if on { "Enable clip" } else { "Disable clip" }, |p| p.set_clip_enabled(c, on)))?;
            }
            "renameClip" => {
                let c = need(r.clip_id)?;
                let name = r.name.clone();
                edit(perform(h, open, "Rename clip", |p| p.rename_clip(c, name.as_deref())))?;
            }
            "setClipLabel" => {
                let c = need(r.clip_id)?;
                let label = r.clip_label.clone();
                edit(perform(h, open, "Label clip", |p| p.set_clip_label(c, label.as_deref())))?;
            }
            // Sound tracks of a file (audio_streams.rs).
            "addCaptions" | "restyleCaptions" | "resegmentCaptions" | "setCaptionSpeaker" | "addTranslatedCaptions" => {
                caption_request(h, open, &r)?;
            }
            "applyMusicRemix" => {
                let (c, plan) = (need(r.clip_id)?, need(r.plan.clone())?);
                let fade = r.crossfade.unwrap_or_default();
                perform_any(h, open, "Remix", |p| p.apply_music_remix(&plan, c, r.time, fade).map(|_| ()))?;
            }
            "setAudioStream" => {
                let c = need(r.clip_id)?;
                edit(perform(h, open, "Audio track", |p| p.set_audio_stream(c, r.audio_stream)))?;
            }
            "mergeAudioStreams" => {
                let c = need(r.clip_id)?;
                out["clipID"] = json!(edit(perform(h, open, "Merge audio tracks", |p| p.merge_audio_streams(c)))?.id);
            }
            "separateAudioStreams" => {
                let c = need(r.clip_id)?;
                let clips = edit(perform(h, open, "Separate audio tracks", |p| p.separate_audio_streams(c)))?;
                out["clipIDs"] = json!(clips.iter().map(|c| c.id).collect::<Vec<_>>());
            }
            // Submixes, sends and strip effects (mix.rs).
            "addSubmix" => {
                let name = r.name.clone();
                out["itemID"] = json!(edit(perform(h, open, "Add submix", |p| Ok(p.add_submix(name.as_deref()).id)))?);
            }
            "removeSubmix" => { let id = need(r.submix_id)?; edit(perform(h, open, "Remove submix", |p| p.remove_submix(id)))?; }
            "renameSubmix" => {
                let (id, name) = (need(r.submix_id)?, need(r.name.clone())?);
                edit(perform(h, open, "Rename submix", |p| p.rename_submix(id, &name)))?;
            }
            "moveSubmix" => {
                let (id, index) = (need(r.submix_id)?, need(r.index)?);
                edit(perform(h, open, "Move submix", |p| p.move_submix(id, index)))?;
            }
            "setSubmixVolume" => {
                let (id, v) = (need(r.submix_id)?, need(r.volume)?);
                edit(perform(h, open, "Submix volume", |p| p.set_submix_volume(id, v)))?;
            }
            "setSubmixPan" => {
                let (id, v) = (need(r.submix_id)?, need(r.pan)?);
                edit(perform(h, open, "Submix pan", |p| p.set_submix_pan(id, v)))?;
            }
            "setSubmixMuted" => {
                let (id, m) = (need(r.submix_id)?, need(r.muted)?);
                edit(perform(h, open, if m { "Mute submix" } else { "Unmute submix" }, |p| p.set_submix_muted(id, m)))?;
            }
            "setSubmixSolo" => {
                let (id, solo, exclusive) = (need(r.submix_id)?, need(r.solo)?, r.exclusive.unwrap_or(false));
                edit(perform(h, open, if solo { "Solo submix" } else { "Unsolo submix" }, |p| p.set_submix_solo(id, solo, exclusive)))?;
            }
            "setSubmixOutput" => {
                let (id, o) = (need(r.submix_id)?, r.output);
                edit(perform(h, open, "Submix output", |p| p.set_submix_output(id, o)))?;
            }
            "setTrackOutput" => {
                let (id, o) = (need(r.track_id)?, r.output);
                edit(perform(h, open, "Track output", |p| p.set_track_output(id, o)))?;
            }
            "addSend" => {
                let (t, s) = (need(r.track_id)?, need(r.submix_id)?);
                let (level, pre) = (r.level.unwrap_or(1.0), r.pre_fader.unwrap_or(false));
                out["itemID"] = json!(edit(perform(h, open, "Add send", |p| p.add_send(t, s, level, pre)))?.id);
            }
            "removeSend" => {
                let (s, t) = (need(r.send_id)?, need(r.track_id)?);
                edit(perform(h, open, "Remove send", |p| p.remove_send(s, t)))?;
            }
            "setSendLevel" => {
                let (s, t, l) = (need(r.send_id)?, need(r.track_id)?, need(r.level)?);
                edit(perform(h, open, "Send level", |p| p.set_send_level(s, t, l)))?;
            }
            "setSendPreFader" => {
                let (s, t, pre) = (need(r.send_id)?, need(r.track_id)?, need(r.pre_fader)?);
                edit(perform(h, open, "Send pre-fader", |p| p.set_send_pre_fader(s, t, pre)))?;
            }
            "addMixEffect" => {
                let (strip, kind) = (mix_strip(&r)?, need(r.effect_kind.clone())?);
                if crate::audio_effects::audio_effect_kind(&kind).is_none() { return Err(EditError::OutOfRange.to_string()); }
                out["effectID"] = json!(edit(perform(h, open, "Add mix effect", |p| p.add_mix_effect(&kind, strip)))?.id);
            }
            "removeMixEffect" => {
                let (strip, e) = (mix_strip(&r)?, need(r.effect_id)?);
                edit(perform(h, open, "Remove mix effect", |p| p.remove_mix_effect(e, strip)))?;
            }
            "moveMixEffect" => {
                let (strip, e, index) = (mix_strip(&r)?, need(r.effect_id)?, need(r.index)?);
                edit(perform(h, open, "Move mix effect", |p| p.move_mix_effect(e, strip, index)))?;
            }
            "setMixEffectEnabled" => {
                let (strip, e, on) = (mix_strip(&r)?, need(r.effect_id)?, need(r.enabled)?);
                let name = if on { "Turn on mix effect" } else { "Turn off mix effect" };
                edit(perform(h, open, name, |p| p.set_mix_effect_enabled(e, strip, on)))?;
            }
            "setMixEffectParameter" => {
                let (strip, e, key, v) = (mix_strip(&r)?, need(r.effect_id)?, need(r.key.clone())?, need(r.value)?);
                let time = r.time;
                edit(perform(h, open, "Mix effect setting", |p| p.set_mix_effect_parameter(&key, e, strip, v, time)))?;
            }
            "setMixEffectKeyframing" => {
                let (strip, e, key) = (mix_strip(&r)?, need(r.effect_id)?, need(r.key.clone())?);
                let (on, time) = (need(r.on)?, need(r.time)?);
                let name = if on { "Animate mix effect" } else { "Stop animating mix effect" };
                edit(perform(h, open, name, |p| p.set_mix_effect_keyframing(on, &key, e, strip, time)))?;
            }
            "setMixEffectKeyframeEasing" => {
                let (strip, e, key) = (mix_strip(&r)?, need(r.effect_id)?, need(r.key.clone())?);
                let (easing, time) = (need(r.easing)?, need(r.time)?);
                edit(perform(h, open, "Mix keyframe easing", |p| p.set_mix_effect_keyframe_easing(easing, &key, e, strip, time)))?;
            }
            "removeMixEffectKeyframe" => {
                let (strip, e, key, time) = (mix_strip(&r)?, need(r.effect_id)?, need(r.key.clone())?, need(r.time)?);
                edit(perform(h, open, "Remove mix keyframe", |p| p.remove_mix_effect_keyframe(&key, e, strip, time)))?;
            }
            "setMixAutomation" => {
                let (strip, param, points) = (mix_strip(&r)?, mix_automation_parameter(&r)?, need(r.points.as_ref())?);
                let points: Vec<(Time, f64)> = points.iter().map(|p| (p.time, p.value)).collect();
                edit(perform(h, open, "Mix automation", |p| p.set_mix_automation(&points, param, strip)))?;
            }
            "clearMixAutomation" => {
                let (strip, param) = (mix_strip(&r)?, mix_automation_parameter(&r)?);
                edit(perform(h, open, "Clear mix automation", |p| p.clear_mix_automation(param, strip)))?;
            }
            "setMixVoiceMic" => {
                let (strip, e, mic) = (mix_strip(&r)?, need(r.effect_id)?, need(r.voice_mic.clone())?);
                edit(perform(h, open, "Microphone", |p| p.set_mix_voice_mic(&mic, e, strip)))?;
            }
            "closeGaps" => {
                let id = need(r.track_id)?;
                edit(perform(h, open, "Close gaps", |p| p.close_gaps(id)))?;
            }
            "newSequence" => {
                let name = r.name.clone().unwrap_or_default();
                out["sequenceID"] = json!(edit(perform(h, None, "New sequence", |p| p.new_sequence(&name)))?);
            }
            "duplicateSequence" => {
                let id = need(r.sequence_id)?;
                out["sequenceID"] = json!(edit(perform(h, None, "Duplicate sequence", |p| p.duplicate_sequence(id)))?);
            }
            "highlights" => {
                use crate::highlights::*;
                let (media, action) = (need(r.media_id)?, need(r.highlight_action.clone())?);
                let mut signals = need(r.highlight_signals.clone())?;
                signals.media_id = media;
                let hits = r.transcript.as_ref().map(|t| HighlightKeywords::standard().hits(&t.words)).unwrap_or_default();
                let scores = HighlightScorer::score(&signals, &hits, &r.highlight_weights.unwrap_or_default());
                let settings = r.highlight_settings.unwrap_or_default();
                let found = |p: &Project| HighlightFinder::find(&scores, signals.duration, &settings, None, Some(p.settings.frame_rate));
                match action.as_str() {
                    "markers" => {
                        perform_any(h, open, "Add highlight markers", |p| { let f = found(p); p.add_highlight_markers(&f, media, None, MarkerColor::Red) })?;
                    }
                    "subclips" => {
                        let made = perform_any(h, None, "Make highlight subclips", |p| { let f = found(p); p.make_highlight_subclips(&f, media, HIGHLIGHT_BIN_NAME, None) })?;
                        out["itemIDs"] = json!(made.1);
                    }
                    "assemble" => {
                        let (name, crossfade) = (r.name.clone(), r.duration.unwrap_or(Time::ZERO));
                        let id = perform_any(h, None, "Assemble highlights", |p| { let f = found(p); p.assemble_highlights(&f, media, name.as_deref(), crossfade) })?;
                        out["itemID"] = json!(id);
                    }
                    _ => return Err(MISSING.to_string()),
                }
            }
            "autoReframe" => {
                use crate::tracking::{TrackSample, TrackedPath};
                let id = need(r.clip_id)?;
                let subject = TrackedPath::new(need(r.subject.clone())?.into_iter().map(|s| TrackSample::new(s.time, s.b)).collect());
                let smoothness = r.smoothness.unwrap_or(50.0);
                let zoom = r.zoom;
                edit(perform(h, open, "Auto reframe", |p| p.auto_reframe_zoomed(id, &subject, smoothness, zoom)))?;
            }
            "autoCensor" => {
                use crate::censor::{word_id, CensorSound, WordCensor};
                use std::collections::HashMap;
                let (template, sound) = (need(r.transcript.clone())?, need(r.censor_sound)?);
                let cleanup = r.cleanup.clone().unwrap_or_default();
                let (pitch, level, samples, remove) = (r.pitch.unwrap_or(1000.0), r.level.unwrap_or(1.0), r.samples.clone(), r.remove_previous == Some(true));
                edit(perform(h, open, "Censor words", |p| {
                    let transcripts: HashMap<Id, crate::transcript::Transcript> = p.media.iter()
                        .map(|m| { let mut t = template.clone(); t.media_id = m.id; (m.id, t) }).collect();
                    let none = HashMap::new();
                    let (mut choices, mut replacements) = (HashMap::new(), HashMap::new());
                    for hit in p.censor_hits(&transcripts, &cleanup, None, &none) {
                        let id = word_id(hit.clip_id, hit.index);
                        choices.insert(id.clone(), sound);
                        if let Some(samples) = &samples {
                            let floats: Vec<f32> = samples.iter().map(|&v| v as f32).collect();
                            let data = WordCensor::encode(&floats, sound == CensorSound::Reverse);
                            replacements.insert(id, (0..8).map(|s| (s, data.clone())).collect::<HashMap<i64, Vec<u8>>>());
                        }
                    }
                    let removing = if remove { p.previous_censors(&transcripts, &cleanup, None, &none) } else { vec![] };
                    p.auto_censor(&transcripts, &choices, &cleanup, pitch, level, &replacements, &removing, &none)
                }))?;
            }
            "addTemplate" => {
                let (template, time) = (need(r.template)?, need(r.time)?);
                let (options, duration, nest) = (r.options, r.duration, r.nest.unwrap_or(false));
                let name = format!("Add {}", template.title().to_lowercase());
                out["clipIDs"] = json!(edit(perform(h, open, &name, |p| p.add_template(template, options.as_ref(), time, duration, nest)))?);
            }
            "insertGraphic" => {
                let (t, time, mode) = (need(r.track_id)?, need(r.time)?, place_mode(r.mode.as_deref())?);
                let content = match r.graphic { Some(g) => g, None => GraphicContent::shape(need(r.shape_kind)?, Some(crate::graphics::Rgba::WHITE)) };
                let duration = r.duration.unwrap_or(Project::STILL_DURATION);
                out["clipID"] = json!(edit(perform(h, open, "Add graphic", |p| {
                    p.insert_graphic(&content, None, r.name.as_deref(), t, time, duration, mode)
                }))?.id);
            }
            "setGraphic" => {
                let c = need(r.clip_id)?;
                perform_any(h, open, "Edit graphic", |p| p.set_graphic(c, r.graphic.as_ref()))?;
            }
            "setShapeParameter" => {
                let (c, s, k, v) = (need(r.clip_id)?, need(r.shape_id)?, need(r.shape_parameter)?, need(r.value)?);
                perform_any(h, open, "Shape", |p| p.set_shape_parameter(k, s, c, v, r.time))?;
            }
            "setShapeKeyframing" => {
                let (c, s, k, on, time) = (need(r.clip_id)?, need(r.shape_id)?, need(r.shape_parameter)?, need(r.on)?, need(r.time)?);
                perform_any(h, open, "Keyframes", |p| p.set_shape_keyframing(on, k, s, c, time))?;
            }
            "setShapeKeyframeEasing" => {
                let (c, s, k, e, time) = (need(r.clip_id)?, need(r.shape_id)?, need(r.shape_parameter)?, need(r.easing)?, need(r.time)?);
                perform_any(h, open, "Keyframe easing", |p| p.set_shape_keyframe_easing(e, k, s, c, time))?;
            }
            "removeShapeKeyframe" => {
                let (c, s, k, time) = (need(r.clip_id)?, need(r.shape_id)?, need(r.shape_parameter)?, need(r.time)?);
                perform_any(h, open, "Remove keyframe", |p| p.remove_shape_keyframe(k, s, c, time))?;
            }

            "beginDrag" => h.begin_drag(),
            "endDrag" => h.end_drag(r.name.as_deref().unwrap_or("Edit")),
            "cancelDrag" => h.cancel_drag(),
            "undo" => { h.undo(); }
            "redo" => { h.redo(); }
            "snap" => {
                let points = view(h, open).snap_points(r.clip_id, &r.extra.unwrap_or_default());
                if let Some(t) = Project::snap(need(r.time)?, &points, need(r.tolerance)?) { out["time"] = json!(t); }
                changes = false;
            }
            other => return Err(format!("Unknown request: {other}")),
        }
        // Undo can take away the sequence being edited.
        if self.open.is_some_and(|id| self.history.project().nested_sequence(id).is_none()) { self.open = None; }
        if changes {
            let h = &self.history;
            out["state"] = json!({
                "project": h.project(), "canUndo": h.can_undo(), "canRedo": h.can_redo(),
                "undoName": h.undo_name(), "redoName": h.redo_name(), "dragging": h.is_dragging(), "open": self.open,
            });
        }
        Ok(out)
    }
}

fn named<T: serde::de::DeserializeOwned>(name: &Option<String>) -> Result<T, String> {
    let name = name.clone().ok_or("missing parameter")?;
    serde_json::from_value(Value::String(name.clone())).map_err(|_| format!("unknown parameter {name}"))
}
fn color_parameter(name: &Option<String>) -> Result<ColorParameter, String> { named(name) }
fn mask_parameter(name: &Option<String>) -> Result<MaskParameter, String> { named(name) }
/// The captions' requests (captions.rs).
fn caption_request(h: &mut History, open: Option<Id>, r: &Request) -> Result<(), String> {
    use crate::captions::{self, CaptionError, CaptionStyle};
    let style = || r.caption_style.clone().unwrap_or_default();
    match r.op.as_str() {
        "addCaptions" => {
            let words = need(r.caption_words.clone())?;
            let style = r.caption_style.clone()
                .or_else(|| r.caption_preset.as_deref().and_then(captions::preset).map(|p| p.style)).unwrap_or_default();
            let name = r.name.clone().unwrap_or_else(|| "Captions".into());
            perform_any(h, open, "Add captions", |p| -> Result<(), CaptionError> {
                let lines = captions::timed_caption_lines(&words, &style, p.settings.frame_rate);
                captions::add_captions_named(p, &lines, &style, &name).map(|_| ())
            })?;
        }
        "restyleCaptions" => {
            let (track, style) = (need(r.track_id)?, need(r.caption_style.clone())?);
            perform_any(h, open, "Caption style", |p| captions::restyle_captions(p, track, &style))?;
        }
        "resegmentCaptions" => {
            let (track, style) = (need(r.track_id)?, need(r.caption_style.clone())?);
            let keep = r.keep_looks.unwrap_or(true);
            perform_any(h, open, "Captions", |p| captions::resegment_captions(p, track, &style, keep))?;
        }
        "setCaptionSpeaker" => {
            let id = need(r.clip_id)?;
            let style: Option<CaptionStyle> = r.caption_style.clone();
            perform_any(h, open, "Speaker", |p| captions::set_caption_speaker(p, id, r.speaker, style.as_ref()))?;
        }
        _ => {
            let (track, ids, texts) = (need(r.track_id)?, need(r.clip_ids.clone())?, need(r.translations.clone())?);
            let translations: std::collections::HashMap<Id, String> = ids.into_iter().zip(texts).collect();
            let language = r.name.clone().unwrap_or_default();
            let style = style();
            perform_any(h, open, "Translated captions", |p| captions::add_translated_captions(p, track, &translations, &language, &style).map(|_| ()))?;
        }
    }
    Ok(())
}

/// Colours given as lists of red, green, blue (missing channels 0).
fn sampled(colors: &[Vec<f64>]) -> Vec<[f64; 3]> { colors.iter().map(|c| [0, 1, 2].map(|i| c.get(i).copied().unwrap_or(0.0))).collect() }
