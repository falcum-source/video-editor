//! Writes a CMX 3600 edit decision list, as Core/Sources/EditorCore/Exchange/EDLExporter.swift (the reverse of
//! import/edl.rs): the first video track and up to four audio tracks, one event per clip with reel, channel, edit
//! kind and source and record timecodes (record starting at `ExchangeOptions::start_hour`). Transitions are
//! dissolves (or wipes) whose second line is the incoming clip, fades dissolve from or to black (`BL`), speed is an
//! `M2` line, and clip and file names and markers are comments.

use super::{split_extension, Context};
use crate::model::*;
use crate::time::{FrameRate, Time};
use std::collections::{HashMap, HashSet};

pub(crate) fn write(context: &mut Context) -> String { Writer::new(context).document() }

/// "01:00:00:00", or "01:00:00;00" with drop-frame numbering (29.97 and 59.94), which skips frame numbers 0 and 1
/// (0–3 at 60) at the start of every minute but each tenth.
pub fn timecode(frame: i64, per_second: i64, drop: bool) -> String {
    let mut n = frame.max(0);
    if drop {
        let skip = per_second / 15;
        let per_ten = per_second * 600 - skip * 9;
        let per_minute = per_second * 60 - skip;
        let (tens, rest) = (n / per_ten, n % per_ten);
        n += skip * 9 * tens + if rest > skip { skip * ((rest - skip) / per_minute) } else { 0 };
    }
    let (f, s) = (n % per_second, n / per_second);
    format!("{:02}:{:02}:{:02}{}{:02}", s / 3600 % 24, s / 60 % 60, s % 60, if drop { ';' } else { ':' }, f)
}

struct Block { start: Time, order: usize, lines: Vec<String> }

fn pad(s: &str, n: usize) -> String {
    let len = s.chars().count();
    if len >= n { s.to_string() } else { format!("{s}{}", " ".repeat(n - len)) }
}

fn color(c: MarkerColor) -> &'static str {
    match c {
        MarkerColor::Red => "RED",
        MarkerColor::Orange | MarkerColor::Yellow => "YELLOW",
        MarkerColor::Green => "GREEN",
        MarkerColor::Blue => "BLUE",
        MarkerColor::Purple => "MAGENTA",
    }
}

struct Writer<'c, 'a> {
    context: &'c mut Context<'a>,
    rate: FrameRate,
    per_second: i64,
    drop: bool,
    base: i64,
    reels: HashMap<Id, String>,
    taken_reels: HashSet<String>,
}

impl<'c, 'a> Writer<'c, 'a> {
    fn new(context: &'c mut Context<'a>) -> Self {
        let rate = context.project.settings.frame_rate;
        let per_second = (rate.per_second().round() as i64).max(1);
        let drop = rate.denominator == 1001 && per_second % 30 == 0;
        let base = context.options.start_hour * (3600 * per_second - if drop { per_second / 15 * 54 } else { 0 });
        let taken_reels = ["BL", "BLK", "BLACK", "AX"].iter().map(|s| s.to_string()).collect();
        Writer { context, rate, per_second, drop, base, reels: HashMap::new(), taken_reels }
    }

    fn frames(&self, t: Time) -> i64 { (t.0 as f64 / self.rate.frame().0 as f64).round() as i64 }
    fn record(&self, t: Time) -> String { timecode(self.base + self.frames(t), self.per_second, self.drop) }
    fn source(&self, t: Time) -> String { timecode(self.frames(t.max(Time::ZERO)), self.per_second, self.drop) }

    /// An event line, its number left as "###" until the events are in order.
    fn line(reel: &str, channel: &str, kind: &str, length: Option<i64>, codes: &[String]) -> String {
        let duration = match length {
            Some(l) => format!("{:03}", l.clamp(0, 999)),
            None => "   ".into(),
        };
        format!("###  {} {} {} {} {}", pad(reel, 8), pad(channel, 5), pad(kind, 4), duration, codes.join(" "))
    }

    /// Up to eight capitals and digits from the file's name, different for every file.
    fn reel(&mut self, item: &MediaItem) -> String {
        if let Some(r) = self.reels.get(&item.id) { return r.clone(); }
        let name = self.context.names.get(&item.id).cloned().unwrap_or_else(|| item.name.clone());
        let upper = split_extension(&name).0.to_uppercase();
        let mut stem: String = upper.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
        if stem.is_empty() { stem = "REEL".into(); }
        stem = stem.chars().take(8).collect();
        let (mut r, mut n) = (stem.clone(), 2);
        while self.taken_reels.contains(&r) {
            let suffix = n.to_string();
            r = format!("{}{suffix}", stem.chars().take(8 - suffix.len()).collect::<String>());
            n += 1;
        }
        self.taken_reels.insert(r.clone());
        self.reels.insert(item.id, r.clone());
        r
    }

    fn document(&mut self) -> String {
        let project = self.context.project;
        let tracks = self.context.timeline(&project.tracks);
        let videos: Vec<usize> = (0..tracks.len()).filter(|&i| tracks[i].kind == TrackKind::Video).collect();
        let audios: Vec<usize> = (0..tracks.len()).filter(|&i| tracks[i].kind == TrackKind::Audio).collect();
        let mut blocks: Vec<Block> = vec![];
        if let Some(&v) = videos.first() { blocks.extend(self.events(&tracks, v, "V", 0)); }
        for &v in videos.iter().skip(1) {
            for clip in &tracks[v].clips {
                let name = self.context.label(clip);
                self.context.warnings.note("An EDL holds only the first video track; clips on others aren't in it", Some(&name));
            }
        }
        for (i, &a) in audios.iter().enumerate() {
            if i >= 4 {
                for clip in &tracks[a].clips {
                    let name = self.context.label(clip);
                    self.context.warnings.note("An EDL holds four audio tracks at most; clips on the others aren't in it", Some(&name));
                }
                continue;
            }
            let channel = if i == 0 { "A".to_string() } else { format!("A{}", i + 1) };
            blocks.extend(self.events(&tracks, a, &channel, i + 1));
        }
        blocks.sort_by_key(|b| (b.start, b.order));
        for marker in &project.markers {
            let note = format!("* LOC: {} {} {}", self.record(marker.time), pad(color(marker.color), 7), marker.name);
            let at = blocks.iter().rposition(|b| b.start <= marker.time).or(if blocks.is_empty() { None } else { Some(0) });
            if let Some(i) = at { blocks[i].lines.push(note); }
        }
        self.context.warnings.note("An EDL holds only cuts, dissolves and speed: titles, effects, volume, opacity and positions aren't in it", None);

        let mut out = format!("TITLE: {}\n", project.name.replace('\n', " "));
        out += if self.drop { "FCM: DROP FRAME\n" } else { "FCM: NON-DROP FRAME\n" };
        for (i, block) in blocks.iter().enumerate() {
            let number = if i + 1 < 1000 { format!("{:03}", i + 1) } else { format!("{}", i + 1) };
            out.push('\n');
            for l in &block.lines {
                match l.strip_prefix("###") {
                    Some(rest) => { out += &number; out += rest; }
                    None => out += l,
                }
                out.push('\n');
            }
        }
        out
    }

    /// Where in its file a clip is at a timeline time, reaching before or after the clip at its speed.
    fn source_time(&self, clip: &Clip, time: Time) -> Time {
        let speed = self.context.average_speed(clip).abs();
        clip.source_start + (time - clip.start).scaled(speed)
    }

    fn events(&mut self, tracks: &[Track], t: usize, channel: &str, order: usize) -> Vec<Block> {
        let project = self.context.project;
        let track = &tracks[t];
        let played = self.context.transitions(tracks, t);
        let mut clips: Vec<&Clip> = vec![];
        for clip in &track.clips {
            let Some(item) = project.media_item(clip.media_id) else { continue };
            match item.kind {
                MediaKind::Title => { let n = self.context.label(clip); self.context.warnings.note("Titles aren't in an EDL", Some(&n)); }
                MediaKind::Adjustment => { let n = self.context.label(clip); self.context.warnings.note("Adjustment layers aren't in the file", Some(&n)); }
                _ => clips.push(clip),
            }
        }
        let mut blocks = vec![];
        for (i, &clip) in clips.iter().enumerate() {
            let item = project.media_item(clip.media_id).expect("checked above");
            self.context.use_item(item);
            let name = self.context.label(clip);
            if item.kind == MediaKind::Sequence { self.context.warnings.note("Compound clips are one source each in an EDL", Some(&name)); }
            let previous = if i > 0 { Some(clips[i - 1]) } else { None };
            let next = clips.get(i + 1).copied();
            let into = played.get(&clip.id).filter(|p| previous.is_some_and(|pr| p.outgoing.id == pr.id && pr.end() == clip.start));
            let out_of = next.and_then(|n| played.get(&n.id).filter(|p| p.outgoing.id == clip.id && clip.end() == n.start));
            let fade_in = into.is_none() && clip.fade_in > Time::ZERO;
            let fade_out = out_of.is_none() && clip.fade_out > Time::ZERO;
            let rec_in = into.map_or(clip.start, |p| p.window.start);
            let rec_out = out_of.map_or(if fade_out { clip.end() - clip.fade_out } else { clip.end() }, |p| p.window.start);
            if rec_out <= rec_in { continue; }
            let speed = self.context.average_speed(clip);
            let mut src_in = self.source_time(clip, rec_in);
            if src_in < Time::ZERO {
                self.context.warnings.note("A dissolve needs media from before a clip's start; the clip starts at its file's start instead", Some(&name));
                src_in = Time::ZERO;
            }
            let src_out = src_in + (rec_out - rec_in).scaled(speed.abs());
            let r = self.reel(item);
            let mut lines = vec![];
            let mut notes = vec![];
            let codes = |w: &Self, a: Time, b: Time, c: Time, d: Time| vec![w.source(a), w.source(b), w.record(c), w.record(d)];
            let prev_item = previous.and_then(|p| project.media_item(p.media_id));
            if let (Some(into), Some(previous), Some(prev_item)) = (into, previous, prev_item) {
                {
                    let at = self.source_time(previous, rec_in);
                    let prev_reel = self.reel(prev_item);
                    lines.push(Self::line(&prev_reel, channel, "C", None, &codes(self, at, at, rec_in, rec_in)));
                    let kind = match into.kind {
                        TransitionKind::CrossDissolve => "D",
                        TransitionKind::WipeLeft | TransitionKind::WipeRight => "W001",
                        _ => {
                            self.context.warnings.note("Transitions other than dissolves and wipes are written as dissolves", Some(&name));
                            "D"
                        }
                    };
                    lines.push(Self::line(&r, channel, kind, Some(self.frames(into.window.duration)), &codes(self, src_in, src_out, rec_in, rec_out)));
                    notes.push(format!("* FROM CLIP NAME: {}", self.context.label(previous)));
                    notes.push(format!("* TO CLIP NAME: {name}"));
                }
            } else if fade_in {
                lines.push(Self::line("BL", channel, "C", None, &codes(self, Time::ZERO, Time::ZERO, rec_in, rec_in)));
                lines.push(Self::line(&r, channel, "D", Some(self.frames(clip.fade_in)), &codes(self, src_in, src_out, rec_in, rec_out)));
                notes.push(format!("* TO CLIP NAME: {name}"));
            } else {
                lines.push(Self::line(&r, channel, "C", None, &codes(self, src_in, src_out, rec_in, rec_out)));
                notes.push(format!("* FROM CLIP NAME: {name}"));
            }
            if item.has_file() {
                let file = self.context.names.get(&item.id).cloned().unwrap_or_else(|| item.name.clone());
                notes.push(format!("* SOURCE FILE: {file}"));
            }
            if speed != 1.0 {
                let mut fps = format!("{:05.1}", speed.abs() * self.per_second as f64);
                if speed < 0.0 { fps = format!("-{fps}"); }
                notes.push(format!("M2   {} {fps}                {}", pad(&r, 8), self.source(src_in)));
            }
            let hidden = if track.kind == TrackKind::Video { track.hidden } else { track.muted || clip.muted };
            if (channel == "V" || order > 0) && hidden {
                self.context.warnings.note("Hidden tracks and muted clips play in an EDL", Some(&name));
            }
            lines.extend(notes);
            blocks.push(Block { start: rec_in, order, lines });
            if fade_out {
                let at = clip.end() - clip.fade_out;
                let s = self.source_time(clip, at);
                let fade_lines = vec![
                    Self::line(&r, channel, "C", None, &codes(self, s, s, at, at)),
                    Self::line("BL", channel, "D", Some(self.frames(clip.fade_out)), &codes(self, Time::ZERO, clip.fade_out, at, clip.end())),
                    format!("* FROM CLIP NAME: {name}"),
                ];
                blocks.push(Block { start: at, order, lines: fade_lines });
            }
        }
        if track.kind == TrackKind::Audio && (track.volume != 1.0 || track.pan != 0.0) {
            self.context.warnings.note("Track volume and pan aren't in an EDL", Some(&track.name));
        }
        blocks
    }
}
