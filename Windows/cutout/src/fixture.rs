//! A synthetic clip whose exact matte is known, for tests: a textured background, a subject (an ellipse with fine
//! "hair" strands a pixel or less wide) moving across it, and optionally a second subject crossing in front, a
//! frame where the subject is hidden, and a scene change. Coverage is worked out with 4 × 4 samples a pixel, so
//! edges and strands have true partial values. Everything is plain arithmetic: the same pictures on any machine.

use crate::image::RgbaImage;
use crate::matte::{Matte, Precision};
use editor_core::{FrameRate, Time};

#[derive(Clone, Debug)]
pub struct Fixture {
    pub width: u32,
    pub height: u32,
    /// Presentation time and duration of each frame (media time).
    pub times: Vec<(Time, Time)>,
    /// A second subject crossing in front of the first.
    pub crossing: bool,
    /// Frames where an occluder hides the subject completely.
    pub hidden: Vec<usize>,
    /// From this frame on, a different scene (other background, subject elsewhere).
    pub cut_at: Option<usize>,
}

impl Fixture {
    /// Evenly spaced frames at `rate` (NTSC rates included: 30000/1001's frame is a whole number of flicks).
    pub fn constant(width: u32, height: u32, rate: FrameRate, count: usize) -> Fixture {
        let f = rate.frame();
        Fixture { width, height, times: (0..count).map(|i| (Time(f.0 * i as i64), f)).collect(), crossing: false,
                  hidden: Vec::new(), cut_at: None }
    }

    /// Frames at irregular times, as a phone's variable-rate video has them.
    pub fn variable(width: u32, height: u32, count: usize) -> Fixture {
        let mut t = 0i64;
        let times = (0..count).map(|i| {
            // Between about 1/24 and 1/60 of a second, in a fixed pattern.
            let d = Time::PER_SECOND / [30, 24, 60, 48, 30, 25][i % 6];
            let at = (Time(t), Time(d));
            t += d;
            at
        }).collect();
        Fixture { width, height, times, crossing: false, hidden: Vec::new(), cut_at: None }
    }

    fn progress(&self, i: usize) -> f32 { i as f32 / (self.times.len().max(2) - 1) as f32 }

    /// How much of point (x, y) (pixels) the subject covers on frame `i`, before occlusion.
    fn subject_at(&self, i: usize, x: f32, y: f32) -> bool {
        let (w, h) = (self.width as f32, self.height as f32);
        let after_cut = self.cut_at.map_or(false, |c| i >= c);
        let p = self.progress(i);
        let (cx, cy) = if after_cut { (w * 0.7, h * 0.4) } else { (w * (0.25 + 0.5 * p), h * 0.55) };
        let (rx, ry) = (w * 0.12, h * 0.25);
        let dx = (x - cx) / rx;
        let dy = (y - cy) / ry;
        if dx * dx + dy * dy <= 1.0 { return true; }
        // Hair: seven strands from the top of the head, a little under a pixel wide, waving with time.
        for s in 0..7 {
            let base_x = cx + rx * (s as f32 - 3.0) / 4.0;
            let top = cy - ry * (1.0 - ((base_x - cx) / rx).powi(2)).max(0.0).sqrt();
            let length = h * 0.12;
            if y < top - length || y > top { continue; }
            let along = (top - y) / length;
            let sway = (along * 3.0 + p * 6.0 + s as f32).sin() * w * 0.01 * along;
            if (x - (base_x + sway)).abs() < 0.4 { return true; }
        }
        false
    }

    /// The crossing subject: a tall bar moving the other way.
    fn crosser_at(&self, i: usize, x: f32, _y: f32) -> bool {
        if !self.crossing { return false; }
        let cx = self.width as f32 * (0.8 - 0.6 * self.progress(i));
        (x - cx).abs() < self.width as f32 * 0.05
    }

    fn occluded(&self, i: usize) -> bool { self.hidden.contains(&i) }

    /// The exact matte of the (first) subject on frame `i`: what is visible of it.
    pub fn truth(&self, i: usize, precision: Precision) -> Matte {
        let mut cov = Vec::with_capacity((self.width * self.height) as usize);
        for y in 0..self.height {
            for x in 0..self.width {
                let mut hits = 0;
                if !self.occluded(i) {
                    for sy in 0..4 { for sx in 0..4 {
                        let (px, py) = (x as f32 + (sx as f32 + 0.5) / 4.0, y as f32 + (sy as f32 + 0.5) / 4.0);
                        if self.subject_at(i, px, py) && !self.crosser_at(i, px, py) { hits += 1; }
                    } }
                }
                cov.push(hits as f32 / 16.0);
            }
        }
        Matte::from_coverage(self.width, self.height, precision, &cov)
    }

    /// Frame `i` as the camera would record it.
    pub fn frame(&self, i: usize) -> RgbaImage {
        let mut image = RgbaImage::new(self.width, self.height);
        let after_cut = self.cut_at.map_or(false, |c| i >= c);
        for y in 0..self.height {
            for x in 0..self.width {
                let mut acc = [0f32; 3];
                for sy in 0..4 { for sx in 0..4 {
                    let (px, py) = (x as f32 + (sx as f32 + 0.5) / 4.0, y as f32 + (sy as f32 + 0.5) / 4.0);
                    let c = if self.occluded(i) && (px - self.width as f32 * 0.5).abs() < self.width as f32 * 0.45 {
                        [40.0, 40.0, 45.0]
                    } else if self.crosser_at(i, px, py) {
                        [30.0, 90.0, 220.0]
                    } else if self.subject_at(i, px, py) {
                        [225.0, 170.0, 120.0]
                    } else if after_cut {
                        [20.0 + 30.0 * ((px / 9.0).floor() % 2.0), 120.0, 60.0]
                    } else {
                        // A gentle gradient with a checker, close in brightness to the subject in places.
                        let check = (((px / 12.0).floor() + (py / 12.0).floor()) % 2.0) * 25.0;
                        [120.0 + px / self.width as f32 * 80.0 + check, 140.0 + check, 160.0 - py / self.height as f32 * 60.0]
                    };
                    for k in 0..3 { acc[k] += c[k]; }
                } }
                image.set_pixel(x, y, [(acc[0] / 16.0).round() as u8, (acc[1] / 16.0).round() as u8,
                                       (acc[2] / 16.0).round() as u8, 255]);
            }
        }
        image
    }
}

/// Serves a fixture's frames to a job.
pub struct FixtureSource(pub Fixture);

impl crate::job::FrameSource for FixtureSource {
    fn frames(&self) -> Vec<(Time, Time)> { self.0.times.clone() }
    fn frame(&mut self, index: usize) -> Result<RgbaImage, String> { Ok(self.0.frame(index)) }
}
