//! Reads a CMX 3600 edit decision list, as Core/Sources/EditorCore/Import/EDLImporter.swift does: one line per edit,
//! with the source reel, the tracks it is on, the kind of edit (cut, dissolve, wipe) and four timecodes (source in
//! and out, record in and out). It names clips and timecodes only, so the files' places are timecodes
//! (`ImportedMedia::source_times_are_timecode`).

use super::builder::*;
use super::ImportError;
use crate::model::*;
use crate::time::FrameRate;
use std::collections::{BTreeSet, HashMap};

#[derive(Clone, Debug)]
pub struct Event {
    pub number: String,
    pub reel: String,
    pub video: bool,
    pub audio: Vec<i64>,
    /// "C", "D", "W012", "K"…
    pub kind: String,
    pub transition: i64,
    pub source: (i64, i64),
    pub record: (i64, i64),
    pub clip_name: Option<String>,
    pub source_file: Option<String>,
    pub speed: Option<f64>,
}

fn is_tc_separator(c: char) -> bool { c == ':' || c == ';' || c == '.' }

/// Swift's `Character.isNumber`, near enough.
fn is_number(c: char) -> bool { c.is_numeric() }

pub fn is_timecode(s: &str) -> bool {
    let parts: Vec<&str> = s.split(is_tc_separator).filter(|p| !p.is_empty()).collect();
    parts.len() == 4 && parts.iter().all(|p| p.chars().count() == 2 && p.chars().all(is_number))
}

fn words(line: &str) -> Vec<&str> { line.split(char::is_whitespace).filter(|w| !w.is_empty()).collect() }

pub fn is_event_line(line: &str) -> bool {
    let t = words(line);
    t.len() >= 8 && t[0].chars().all(is_number) && t[t.len() - 4..].iter().all(|w| is_timecode(w))
}

/// Frames counted from 00:00:00:00. Drop-frame timecode skips frame numbers 0 and 1 (0–3 at 60) each minute
/// except every tenth, so that it keeps up with the clock at 29.97.
pub fn frames(tc: &str, per_second: i64, drop: bool) -> i64 {
    let p: Vec<i64> = tc.split(is_tc_separator).filter(|p| !p.is_empty()).filter_map(parse_int).collect();
    if p.len() != 4 { return 0; }
    let (h, m, s, f) = (p[0], p[1], p[2], p[3]);
    let mut n = ((h * 60 + m) * 60 + s) * per_second + f;
    if drop {
        let skipped = per_second / 15;
        let minutes = h * 60 + m;
        n -= skipped * (minutes - minutes / 10);
    }
    n
}

/// Foundation's `CharacterSet.newlines`.
fn is_newline(c: char) -> bool { matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}') }

/// Trims Foundation's `.whitespaces` (spaces and tabs, not line breaks).
fn trim_spaces(s: &str) -> &str { s.trim_matches(|c: char| c == '\t' || (c.is_whitespace() && !is_newline(c))) }

/// The text after a prefix of `n` characters.
fn drop_chars(s: &str, n: usize) -> &str { s.char_indices().nth(n).map_or("", |(i, _)| &s[i..]) }

pub fn read(data: &[u8], name: &str, given: Option<FrameRate>) -> Result<ImportBuilder, ImportError> {
    let text = match std::str::from_utf8(data) {
        Ok(t) => t.to_string(),
        // Older EDLs are often Latin-1.
        Err(_) => data.iter().map(|&b| b as char).collect(),
    };
    let lines: Vec<&str> = text.split(is_newline).map(trim_spaces).collect();
    let mut title = name.to_string();
    let mut drop_frame = false;
    let mut highest_frame: i64 = 0;
    for line in &lines {
        let up = line.to_uppercase();
        if up.starts_with("TITLE:") {
            let t = trim_spaces(drop_chars(line, 6));
            if !t.is_empty() { title = t.to_string(); }
        }
        if up.starts_with("FCM:") { drop_frame = drop_frame || !up.contains("NON"); }
        if is_event_line(line) {
            let t = words(line);
            for tc in &t[t.len() - 4..] {
                if tc.contains(';') { drop_frame = true; }
                let last2: String = tc.chars().rev().take(2).collect::<Vec<_>>().into_iter().rev().collect();
                highest_frame = highest_frame.max(parse_int(&last2).unwrap_or(0));
            }
        }
    }
    let mut warnings = vec![];
    let rate = if let Some(given) = given {
        given
    } else if drop_frame {
        if highest_frame >= 30 { FrameRate::NTSC60 } else { FrameRate::NTSC30 }
    } else {
        let rate = if highest_frame >= 30 { FrameRate::FPS60 } else if highest_frame >= 25 { FrameRate::FPS30 }
            else if highest_frame >= 24 { FrameRate::FPS25 } else { FrameRate::FPS24 };
        warnings.push(format!("An EDL doesn't say its frame rate; {} frames per second was assumed from its timecodes. If that is wrong, import it again with the right rate.", rate.numerator));
        rate
    };
    let per_second = (rate.per_second().round() as i64).max(1);
    let drop = drop_frame && rate.denominator == 1001 && per_second % 30 == 0;

    // Events, with the notes under each.
    let mut events: Vec<Event> = vec![];
    let mut last_number = String::new();
    let mut lines_in_event = 0;
    for line in &lines {
        let t = words(line);
        if is_event_line(line) {
            let tcs: Vec<i64> = t[t.len() - 4..].iter().map(|tc| frames(tc, per_second, drop)).collect();
            let kind = t[3].to_uppercase();
            let mut transition = 0;
            if t.len() >= 9 { if let Some(n) = parse_int(t[4]) { transition = n; } }
            let (video, audio) = channels(t[2]);
            events.push(Event { number: t[0].into(), reel: t[1].into(), video, audio, kind, transition,
                                source: (tcs[0], tcs[1]), record: (tcs[2], tcs[3]), clip_name: None, source_file: None, speed: None });
            lines_in_event = if t[0] == last_number { lines_in_event + 1 } else { 1 };
            last_number = t[0].into();
        } else if line.starts_with('*') && !events.is_empty() {
            let note = trim_spaces(&line[1..]);
            let up = note.to_uppercase();
            let after = |prefix: &str| trim_spaces(drop_chars(note, prefix.chars().count())).to_string();
            let last = events.len() - 1;
            if up.starts_with("FROM CLIP NAME:") {
                // In a dissolve the first line is the clip going out.
                let i = if lines_in_event >= 2 { events.len() - 2 } else { last };
                events[i].clip_name = Some(after("FROM CLIP NAME:"));
            } else if up.starts_with("TO CLIP NAME:") {
                events[last].clip_name = Some(after("TO CLIP NAME:"));
            } else if up.starts_with("SOURCE FILE:") {
                events[last].source_file = Some(after("SOURCE FILE:"));
            } else if up.starts_with("CLIP NAME:") {
                events[last].clip_name = Some(after("CLIP NAME:"));
            }
        } else if t.first() == Some(&"M2") && t.len() >= 3 && !events.is_empty() {
            if let Some(fps) = parse_double(t[2]) {
                // Motion: the reel plays at this many frames per second.
                if let Some(e) = events.iter_mut().rev().find(|e| e.reel == t[1]) {
                    let speed = fps / per_second as f64;
                    e.speed = if speed.is_finite() { Some(speed) } else { None };
                }
            }
        }
    }
    if events.is_empty() { return Err(ImportError::NoSequence); }
    // An event without a clip name uses the name another event gave its reel.
    let mut reel_names: HashMap<String, String> = HashMap::new();
    for e in &events {
        if let Some(n) = &e.clip_name { reel_names.entry(e.reel.clone()).or_insert_with(|| n.clone()); }
    }
    for e in events.iter_mut().filter(|e| e.clip_name.is_none()) { e.clip_name = reel_names.get(&e.reel).cloned(); }

    // The file's own size, not a default.
    let mut settings = ProjectSettings { size_chosen: true, ..ProjectSettings::default() };
    settings.frame_rate = rate;
    let mut builder = ImportBuilder::new(title, settings);
    for w in warnings { builder.warn(w); }
    builder.merge_channel_copies = true;
    builder.video_clips_silent = true;
    builder.warn("An EDL holds only cuts and transitions: titles, effects, volume and opacity aren't in it.");

    // Record times usually start at 01:00:00:00: the timeline starts at the hour the first edit is in.
    // A drop-frame hour skips 2 (or 4) frame numbers in 54 of its 60 minutes.
    let hour = 3600 * per_second - if drop { per_second / 15 * 54 } else { 0 };
    let first = events.iter().map(|e| e.record.0).min().unwrap_or(0);
    let base_frames = first / hour * hour;

    let black = ["BL", "BLK", "BLACK"];
    for i in 0..events.len() {
        let e = events[i].clone();
        // The reel of the line before in the same event.
        let previous_reel = if i > 0 && events[i - 1].number == e.number { Some(events[i - 1].reel.clone()) } else { None };
        let label = format!("\u{201C}{}\u{201D} (event {})", e.clip_name.as_deref().unwrap_or(&e.reel), e.number);
        if e.kind.starts_with('K') {
            builder.warn(format!("The key at event {} wasn't brought in.", e.number));
            continue;
        }
        if !e.video && e.audio.is_empty() { continue; }
        let record_in = e.record.0 - base_frames;
        let length = e.record.1 - e.record.0;
        let is_transition = (e.kind.starts_with('D') || e.kind.starts_with('W')) && e.transition > 0;
        let kind = if e.kind.starts_with('W') { TransitionKind::WipeLeft } else { TransitionKind::CrossDissolve };
        if e.kind.starts_with('W') { builder.warn("Wipes were brought in as a left wipe."); }
        let from_black = previous_reel.is_some_and(|r| black.contains(&r.to_uppercase().as_str()));
        if black.contains(&e.reel.to_uppercase().as_str()) {
            // A dissolve to black: the clip before plays on through it and fades out.
            if is_transition { extend_previous(&mut builder, &e, record_in, e.transition, rate, true); }
            continue;
        }
        if length <= 0 { continue; }
        let key = media_key(&mut builder, &e);
        let mut raw = RawClip::new(Some(key), None, label.clone(), ImportTime::frames(record_in, rate), ImportTime::frames(length, rate));
        raw.source_start = ImportTime::frames(e.source.0, rate);
        raw.speed = ImportTime::speed(e.speed.unwrap_or(1.0));
        if e.speed.is_none() && e.source.1 > e.source.0 && e.source.1 - e.source.0 != length {
            raw.speed = ImportTime::speed((e.source.1 - e.source.0) as f64 / length as f64);
        }
        // A negative speed plays backwards, from the same source in (as the exporter writes it).
        raw.reversed = e.speed.unwrap_or(1.0) < 0.0;
        if is_transition {
            let d = e.transition.min(length);
            if !from_black && extend_previous(&mut builder, &e, record_in, d / 2, rate, false) {
                // The cut goes in the middle of the dissolve, where this editor centres its transitions.
                let half = ImportTime::frames(d / 2, rate);
                raw.start += half;
                raw.duration -= half;
                raw.source_start += half.scaled(raw.speed.abs());
                raw.transition_in = Some(transition(kind, ImportTime::frames(d, rate)));
            } else {
                raw.fade_in = ImportTime::frames(d, rate);
            }
        }
        if e.video { builder.add_video(raw.clone(), 0); }
        for channel in &e.audio { builder.add_audio(raw.clone(), channel - 1); }
    }
    Ok(builder)
}

/// "V", "A", "A2", "AA", "B" (picture and first sound), "AA/V", "A1/A2"…
pub fn channels(field: &str) -> (bool, Vec<i64>) {
    let s = field.to_uppercase();
    if s == "B" { return (true, vec![1]); }
    if s == "NONE" { return (false, vec![]); }
    let mut audio: Vec<i64> = vec![];
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == 'A' {
            let mut j = i + 1;
            let mut digits = String::new();
            while j < chars.len() && is_number(chars[j]) { digits.push(chars[j]); j += 1; }
            let fallback = if audio.contains(&1) { 2 } else { 1 };
            audio.push(parse_int(&digits).unwrap_or(fallback));
            i = j;
        } else {
            i += 1;
        }
    }
    let sorted: BTreeSet<i64> = audio.into_iter().collect();
    (s.contains('V'), sorted.into_iter().collect())
}

fn media_key(builder: &mut ImportBuilder, e: &Event) -> String {
    let name = e.clip_name.clone()
        .or_else(|| e.source_file.as_deref().map(|f| last_path_component(f).to_string()))
        .unwrap_or_else(|| e.reel.clone());
    let key = format!("edl:{}", e.source_file.as_deref().unwrap_or(&name));
    if !builder.has_media(&key) {
        let mut d = MediaDraft::new(key.clone(), name.clone(), e.source_file.clone().unwrap_or_default());
        d.reel = Some(e.reel.clone());
        d.source_times_are_timecode = true;
        if looks_like_image(e.source_file.as_deref().unwrap_or(&name)) { d.kind = Some(MediaKind::Image); }
        builder.add_media(d);
    }
    key
}

/// Lengthens the clip that ends where a dissolve starts, on every track the dissolve is on, so it plays into the
/// dissolve. Whether there was one.
fn extend_previous(builder: &mut ImportBuilder, e: &Event, record_in: i64, frames: i64, rate: FrameRate, fade_out: bool) -> bool {
    let at = ImportTime::frames(record_in, rate);
    let by = ImportTime::frames(frames, rate);
    let mut found = false;
    let mut extend = |track: Option<&mut TrackDraft>| {
        let Some(track) = track else { return };
        let Some(clip) = track.clips.iter_mut().rev().find(|c| c.start + c.duration == at) else { return };
        clip.duration += by;
        if fade_out { clip.fade_out = by; }
        found = true;
    };
    if e.video { extend(builder.video.get_mut(&0)); }
    for channel in &e.audio { extend(builder.audio.get_mut(&(channel - 1))); }
    found
}
