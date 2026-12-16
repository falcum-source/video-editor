//! The words shown beside the pointer while a clip is dragged (Premiere's on-screen readouts): how far it moved and
//! where it is now, for moving, slipping and sliding; trims and rolls show their edge (`edge_readout`). And the
//! shuttle speed shown over the Program monitor while J or L is held.

use editor_core::{Clip, FrameRate, Time};

/// "+00:00:01:00", "-00:00:00:05", "00:00:00:00".
pub fn signed(rate: FrameRate, delta: Time) -> String {
    let code = crate::ui::widgets::time_text(rate, Time(delta.0.abs()));
    match delta.0 { 0 => code, d if d > 0 => format!("+{code}"), _ => format!("-{code}") }
}

/// Moving: where the clip starts now, and how far it went.
pub fn moving(rate: FrameRate, start: Time, from: Time) -> String {
    format!("{}  {}", crate::ui::widgets::time_text(rate, start), signed(rate, start - from))
}

/// Slipping: how far the media moved under the clip, and the part of the media it plays now.
pub fn slipping(rate: FrameRate, moved: Time, clip: &Clip) -> String {
    let r = clip.source_range();
    format!("Slip {}   In {}   Out {}", signed(rate, moved), crate::ui::widgets::time_text(rate, r.start), crate::ui::widgets::time_text(rate, r.end()))
}

/// Sliding: how far the clip moved between its neighbours, and where it starts now.
pub fn sliding(rate: FrameRate, moved: Time, clip: &Clip) -> String {
    format!("Slide {}   Start {}", signed(rate, moved), crate::ui::widgets::time_text(rate, clip.start))
}

/// The shuttle's speed over the Program monitor: "▶▶ 4×", "◀ 1×"; None when not shuttling.
pub fn shuttle(speed: f64) -> Option<String> {
    if speed == 0.0 || !speed.is_finite() { return None; }
    let arrows = match (speed < 0.0, speed.abs() > 1.0) { (false, false) => "▶", (false, true) => "▶▶", (true, false) => "◀", (true, true) => "◀◀" };
    Some(format!("{arrows} {:.0}×", speed.abs()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::Id;

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn readouts_say_where_and_how_far() {
        let rate = FrameRate::FPS30;
        assert_eq!(signed(rate, Time::ZERO), "00:00:00:00");
        assert_eq!(signed(rate, s(-1.0)), "-00:00:01:00");
        assert_eq!(moving(rate, s(3.0), s(2.0)), "00:00:03:00  +00:00:01:00");
        let mut clip = Clip::new(Id::new(), s(1.0), s(2.0));
        clip.source_start = s(4.0);
        assert_eq!(slipping(rate, s(0.5), &clip), "Slip +00:00:00:15   In 00:00:04:00   Out 00:00:06:00");
        assert_eq!(sliding(rate, s(-0.1), &clip), "Slide -00:00:00:03   Start 00:00:01:00");
    }

    #[test]
    fn the_shuttle_shows_direction_and_speed() {
        assert_eq!(shuttle(0.0), None);
        assert_eq!(shuttle(2.0).as_deref(), Some("▶▶ 2×"));
        assert_eq!(shuttle(-1.0).as_deref(), Some("◀ 1×"));
        assert_eq!(shuttle(-8.0).as_deref(), Some("◀◀ 8×"));
    }
}
