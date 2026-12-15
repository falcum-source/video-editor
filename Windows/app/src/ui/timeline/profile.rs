//! Measuring the timeline (`DESTINOVA_PROFILE_TIMELINE=<frames>`, best with `--demo-large`): each frame the view
//! scrolls on and every so often zooms in or out, the time spent laying out and painting the timeline is noted,
//! and after that many frames the times are printed and the app quits.

use super::geometry::View;
use parking_lot::Mutex;
use std::time::Duration;

/// The whole window's processor time per frame (eframe's `cpu_usage`: the app, egui's layout and tessellation).
static WHOLE: Mutex<Vec<f32>> = Mutex::new(Vec::new());

/// Called at the start of every frame with the previous frame's time; kept only while measuring.
pub fn note_whole_frame(cpu_seconds: Option<f32>) {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*ON.get_or_init(|| std::env::var_os("DESTINOVA_PROFILE_TIMELINE").is_some()) { return; }
    if let Some(s) = cpu_seconds { WHOLE.lock().push(s); }
}

pub struct Profile {
    frames: usize,
    times: Vec<Duration>,
}

impl Profile {
    /// From the environment; None when not measuring.
    pub fn from_env() -> Option<Profile> {
        let frames = std::env::var("DESTINOVA_PROFILE_TIMELINE").ok()?.parse::<usize>().ok()?.max(10);
        Some(Profile { frames, times: Vec::with_capacity(frames) })
    }

    /// Moves the view on before a frame is drawn: steady scrolling, and a zoom in or out every 40 frames.
    pub fn move_view(&self, view: &mut View) {
        let n = self.times.len();
        view.scroll(37.0);
        if n % 40 == 39 {
            let factor = if (n / 40) % 4 < 2 { 1.6 } else { 1.0 / 1.6 };
            view.zoom_around(factor, view.x0 + view.width / 2.0);
        }
    }

    /// Notes a frame's time; true once enough were measured (the summary is printed then).
    pub fn note(&mut self, took: Duration) -> bool {
        self.times.push(took);
        if self.times.len() < self.frames { return false; }
        eprintln!("{}", summary("timeline", &self.times));
        let whole: Vec<Duration> = WHOLE.lock().iter().map(|s| Duration::from_secs_f32(*s)).collect();
        eprintln!("{}", summary("whole frame", &whole));
        true
    }
}

/// "timeline: 300 frames, mean 1.20 ms, median 1.10 ms, 95% 2.00 ms, max 3.10 ms". The first frames (textures and
/// fonts being made) are left out.
pub fn summary(what: &str, times: &[Duration]) -> String {
    let skip = (times.len() / 10).min(10);
    let mut ms: Vec<f64> = times[skip..].iter().map(|d| d.as_secs_f64() * 1000.0).collect();
    if ms.is_empty() { return format!("{what}: nothing measured"); }
    ms.sort_by(f64::total_cmp);
    let at = |q: f64| ms[((ms.len() - 1) as f64 * q).round() as usize];
    let mean = ms.iter().sum::<f64>() / ms.len() as f64;
    format!("{what}: {} frames, mean {mean:.2} ms, median {:.2} ms, 95% {:.2} ms, max {:.2} ms",
            ms.len(), at(0.5), at(0.95), at(1.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_summary_leaves_out_the_first_frames() {
        let mut t: Vec<Duration> = vec![Duration::from_millis(50); 2];
        t.extend((1..=18).map(Duration::from_millis));
        let s = summary("timeline", &t);
        assert!(s.starts_with("timeline: 18 frames"), "{s}");
        assert!(s.contains("max 18.00 ms"), "{s}");
    }
}
