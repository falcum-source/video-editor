//! Chapters from the timeline's markers, as in Core/Sources/EditorCore/Chapters.swift: YouTube's chapter lines for a
//! video description ("00:00 Intro"), and the samples of a chapter track in the exported file.

use crate::export_settings::ExportRange;
use crate::model::Project;
use crate::subtitles::timed_text::{self, Sample};
use crate::time::{Time, TimeRange};

/// A chapter: where it starts (in the exported video's time) and its name.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Chapter { pub start: Time, pub title: String }

/// Why YouTube may not take the chapter lines as they are.
#[derive(Clone, Debug, PartialEq)]
pub enum ChapterWarning {
    /// No markers in the part exported.
    NoMarkers,
    /// The first marker wasn't at the start: an "Intro" line at 00:00 was added.
    AddedStart,
    /// YouTube needs at least three chapters.
    TooFew { count: usize },
    /// A chapter shorter than ten seconds.
    TooShort { title: String, seconds: f64 },
}

impl ChapterWarning {
    pub fn message(&self) -> String {
        match self {
            ChapterWarning::NoMarkers => "There are no markers to make chapters from. Add a marker where each chapter starts.".into(),
            ChapterWarning::AddedStart => "YouTube needs the first chapter at 00:00, so an \"Intro\" chapter was added there.".into(),
            ChapterWarning::TooFew { count } =>
                format!("YouTube needs at least 3 chapters; there {}.", if *count == 1 { "is 1".to_string() } else { format!("are {count}") }),
            ChapterWarning::TooShort { title, seconds } =>
                format!("The chapter \"{title}\" is only {} seconds long; YouTube needs at least 10 seconds each.", *seconds as i64),
        }
    }
}

/// YouTube's timestamps: "01:05", or "1:01:05" for a video an hour or longer.
fn timestamp(seconds: i64, hours: bool) -> String {
    let s = seconds.max(0);
    if hours { format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60) } else { format!("{:02}:{:02}", s / 60, s % 60) }
}

impl Project {
    /// The markers in the range as chapters, in order, timed from the range's start. Unnamed markers are called
    /// "Chapter 1"…; line breaks in names become spaces. Two markers at the same time make one chapter.
    pub fn chapters(&self, range: ExportRange) -> Vec<Chapter> {
        let Some(window) = range.resolve(self) else { return vec![] };
        let mut inside: Vec<_> = self.markers.iter().filter(|m| m.time >= window.start && m.time < window.end()).collect();
        inside.sort_by_key(|m| m.time);
        let mut out: Vec<Chapter> = vec![];
        for marker in inside {
            let start = marker.time - window.start;
            if out.last().is_some_and(|c| c.start == start) { continue; }
            let name = marker.name.split(['\n', '\r']).filter(|l| !l.is_empty()).collect::<Vec<_>>().join(" ").trim().to_string();
            let title = if name.is_empty() { format!("Chapter {}", out.len() + 1) } else { name };
            out.push(Chapter { start, title });
        }
        out
    }

    /// YouTube's chapter lines for a video description, and what YouTube would object to. The first line is always
    /// at 00:00 (an "Intro" is added when no marker is in the first second).
    pub fn youtube_chapters(&self, range: ExportRange) -> (String, Vec<ChapterWarning>) {
        let mut chapters = self.chapters(range);
        let length = range.resolve(self).map(|r| r.duration).unwrap_or(Time::ZERO);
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
        let lines: Vec<String> = chapters.iter().enumerate().map(|(i, c)| format!("{} {}", timestamp(seconds[i], hours), c.title)).collect();
        (lines.join("\n"), warnings)
    }

    /// The chapters as the samples of a chapter track over the window (timeline time): each lasts until the next;
    /// before the first marker an "Intro".
    pub fn chapter_samples(&self, window: TimeRange) -> Vec<Sample> {
        let list = self.chapters(ExportRange::Range(window));
        if list.is_empty() { return vec![]; }
        let mut cues: Vec<(String, TimeRange)> = vec![];
        if list[0].start > Time::ZERO { cues.push(("Intro".into(), TimeRange::new(window.start, list[0].start))); }
        for (i, chapter) in list.iter().enumerate() {
            let start = window.start + chapter.start;
            let end = if i + 1 < list.len() { window.start + list[i + 1].start } else { window.end() };
            cues.push((chapter.title.clone(), TimeRange::new(start, end - start)));
        }
        timed_text::samples(&cues, window)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;
    use crate::time::FrameRate;

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn marked(times: &[(f64, &str)], length: f64) -> Project {
        let mut p = Project::new("Chapters");
        p.settings.frame_rate = FrameRate::FPS30;
        let item = MediaItem::new("photo", MediaKind::Image, "photo.jpg", Time::ZERO);
        let id = item.id;
        p.media.push(item);
        let mut clip = Clip::new(id, Time::ZERO, s(length));
        clip.duration = s(length);
        p.tracks[0].clips.push(clip);
        for &(t, name) in times { p.add_marker(s(t), name, MarkerColor::Blue); }
        p
    }

    #[test]
    fn youtube_chapters() {
        let p = marked(&[(0.0, "Intro"), (65.0, "Setup"), (30.6, "Unboxing")], 120.0);
        assert_eq!(p.youtube_chapters(ExportRange::Whole), ("00:00 Intro\n00:30 Unboxing\n01:05 Setup".to_string(), vec![]));
    }

    #[test]
    fn youtube_chapter_warnings() {
        let p = marked(&[(5.0, "A"), (12.0, ""), (40.0, "Line\nbreak")], 45.0);
        let (text, warnings) = p.youtube_chapters(ExportRange::Whole);
        assert_eq!(text, "00:00 Intro\n00:05 A\n00:12 Chapter 2\n00:40 Line break");
        assert_eq!(warnings, vec![ChapterWarning::AddedStart, ChapterWarning::TooShort { title: "Intro".into(), seconds: 5.0 },
                                  ChapterWarning::TooShort { title: "A".into(), seconds: 7.0 },
                                  ChapterWarning::TooShort { title: "Line break".into(), seconds: 5.0 }]);
        assert_eq!(marked(&[], 120.0).youtube_chapters(ExportRange::Whole).1, vec![ChapterWarning::NoMarkers]);
        assert_eq!(marked(&[(0.5, "Only")], 120.0).youtube_chapters(ExportRange::Whole).1, vec![ChapterWarning::TooFew { count: 1 }]);
        assert!(!ChapterWarning::TooFew { count: 2 }.message().is_empty());
    }

    #[test]
    fn chapters_in_a_range_and_long_videos() {
        let p = marked(&[(10.0, "A"), (20.0, "B"), (3700.0, "C")], 4000.0);
        let ranged = p.chapters(ExportRange::Range(TimeRange::new(s(15.0), s(85.0))));
        assert_eq!(ranged, vec![Chapter { start: s(5.0), title: "B".into() }]);
        let text = p.youtube_chapters(ExportRange::Whole).0;
        assert!(text.ends_with("1:01:40 C") && text.starts_with("0:00:00 Intro"));
    }

    #[test]
    fn chapter_samples() {
        let p = marked(&[(10.0, "A"), (20.0, "B")], 30.0);
        let window = TimeRange::new(Time::ZERO, s(30.0));
        let samples = p.chapter_samples(window);
        assert_eq!(samples.iter().map(|x| x.text.as_str()).collect::<Vec<_>>(), ["Intro", "A", "B"]);
        assert_eq!(samples.last().unwrap().range.end(), s(30.0));
        assert!(marked(&[], 30.0).chapter_samples(window).is_empty());
    }
}
