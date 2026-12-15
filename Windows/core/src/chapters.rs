//! Chapters from the timeline's markers, as Core/Sources/EditorCore/Chapters.swift: as YouTube's chapter lines for
//! a video description ("00:00 Intro"), and as a chapter track in the exported file.

use crate::exchange::is_newline;
use crate::export_settings::ExportRange;
use crate::model::Project;
use crate::subtitles::timed_text::{self, Sample};
use crate::time::{Time, TimeRange};

/// A chapter: where it starts (in the exported video's time) and its name.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Chapter {
    pub start: Time,
    pub title: String,
}

/// Why YouTube may not take the chapter lines as they are, in words for the user.
#[derive(Clone, Debug, PartialEq)]
pub enum ChapterWarning {
    /// No markers in the part exported.
    NoMarkers,
    /// The first marker wasn't at the start: an "Intro" line at 00:00 was added (YouTube needs one there).
    AddedStart,
    /// YouTube needs at least three chapters.
    TooFew { count: usize },
    /// A chapter is shorter than YouTube's ten seconds.
    TooShort { title: String, seconds: f64 },
}

impl ChapterWarning {
    pub fn message(&self) -> String {
        match self {
            ChapterWarning::NoMarkers => "There are no markers to make chapters from. Add a marker where each chapter starts.".into(),
            ChapterWarning::AddedStart => "YouTube needs the first chapter at 00:00, so an \"Intro\" chapter was added there.".into(),
            ChapterWarning::TooFew { count } => format!("YouTube needs at least 3 chapters; there {}.",
                                                        if *count == 1 { "is 1".to_string() } else { format!("are {count}") }),
            ChapterWarning::TooShort { title, seconds } => format!(
                "The chapter \"{title}\" is only {} seconds long; YouTube needs at least 10 seconds each.", *seconds as i64),
        }
    }
}

/// "00:05", or "1:00:05" for a video an hour or longer.
fn timestamp(seconds: i64, hours: bool) -> String {
    let s = seconds.max(0);
    if hours { format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60) } else { format!("{:02}:{:02}", s / 60, s % 60) }
}

impl Project {
    /// The markers in the range as chapters, in order, timed from the range's start. Unnamed markers are called
    /// "Chapter 1", "Chapter 2"…; line breaks in names become spaces. Two markers at the same time make one chapter.
    pub fn chapters(&self, range: ExportRange) -> Vec<Chapter> {
        let Some(window) = range.resolve(self) else { return vec![] };
        let mut inside: Vec<_> = self.markers.iter().filter(|m| m.time >= window.start && m.time < window.end()).collect();
        inside.sort_by_key(|m| m.time);
        let mut out: Vec<Chapter> = vec![];
        for marker in inside {
            let start = marker.time - window.start;
            if out.last().is_some_and(|c| c.start == start) { continue; }
            let name = marker.name.split(is_newline).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" ");
            let name = name.trim_matches(|c: char| c == ' ' || c == '\t' || (c.is_whitespace() && !is_newline(c)));
            let title = if name.is_empty() { format!("Chapter {}", out.len() + 1) } else { name.to_string() };
            out.push(Chapter { start, title });
        }
        out
    }

    /// YouTube's chapter lines for a video description, and what YouTube would object to. The first line is always
    /// at 00:00 (an "Intro" is added when no marker is in the first second). Times are whole seconds, "MM:SS", or
    /// "H:MM:SS" when the video is an hour or longer.
    pub fn youtube_chapters(&self, range: ExportRange) -> (String, Vec<ChapterWarning>) {
        let mut chapters = self.chapters(range);
        let length = range.resolve(self).map_or(Time::ZERO, |r| r.duration);
        if chapters.is_empty() { return (String::new(), vec![ChapterWarning::NoMarkers]); }
        let mut warnings = vec![];
        // Whole seconds, as YouTube reads them; a marker in the first second counts as the start.
        let mut seconds: Vec<i64> = chapters.iter().map(|c| c.start.0 / Time::PER_SECOND).collect();
        if seconds[0] > 0 {
            chapters.insert(0, Chapter { start: Time::ZERO, title: "Intro".into() });
            seconds.insert(0, 0);
            warnings.push(ChapterWarning::AddedStart);
        } else {
            chapters[0].start = Time::ZERO;
        }
        if chapters.len() < 3 { warnings.push(ChapterWarning::TooFew { count: chapters.len() }); }
        let total = length.0 / Time::PER_SECOND;
        for i in 0..chapters.len() {
            let end = if i + 1 < chapters.len() { seconds[i + 1] } else { total };
            let long = end - seconds[i];
            if long < 10 { warnings.push(ChapterWarning::TooShort { title: chapters[i].title.clone(), seconds: long.max(0) as f64 }); }
        }
        let hours = total >= 3600;
        let lines: Vec<String> = (0..chapters.len()).map(|i| format!("{} {}", timestamp(seconds[i], hours), chapters[i].title)).collect();
        (lines.join("\n"), warnings)
    }

    /// The chapters as the samples of a chapter track over the window (timeline time): each chapter lasts until the
    /// next; before the first marker an "Intro" (a chapter track must start at the beginning).
    pub fn chapter_samples(&self, window: TimeRange) -> Vec<Sample> {
        let list = self.chapters(ExportRange::Range(window));
        if list.is_empty() { return vec![]; }
        let span = |a: Time, b: Time| TimeRange::new(a, b - a);
        let mut cues: Vec<(String, TimeRange)> = vec![];
        if list[0].start > Time::ZERO { cues.push(("Intro".into(), span(window.start, window.start + list[0].start))); }
        for (i, chapter) in list.iter().enumerate() {
            let start = window.start + chapter.start;
            let end = if i + 1 < list.len() { window.start + list[i + 1].start } else { window.end() };
            cues.push((chapter.title.clone(), span(start, end)));
        }
        timed_text::samples(&cues, window)
    }
}
