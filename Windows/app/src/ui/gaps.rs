//! Go to next / previous gap: a gap is a stretch of the sequence where no track has a clip, between the first
//! clip and the end of the last (Premiere's "Go to Next Gap in Sequence"). The playhead lands on where it begins.

use editor_core::{Project, Time};

/// Where every gap begins, earliest first.
fn gap_starts(p: &Project) -> Vec<Time> {
    let mut spans: Vec<(Time, Time)> = p.tracks.iter().flat_map(|t| t.clips.iter().map(|c| (c.start, c.end()))).collect();
    spans.sort();
    let mut out = vec![];
    let Some(&(_, mut covered)) = spans.first() else { return out };
    for (start, end) in spans {
        if start > covered { out.push(covered); }
        covered = covered.max(end);
    }
    out
}

/// The first gap beginning after `at`.
pub fn next_gap(p: &Project, at: Time) -> Option<Time> { gap_starts(p).into_iter().find(|&g| g > at) }

/// The last gap beginning before `at`.
pub fn previous_gap(p: &Project, at: Time) -> Option<Time> { gap_starts(p).into_iter().rev().find(|&g| g < at) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gaps_are_where_no_track_has_a_clip() {
        // The demo project's clips touch, or sit over each other: it has no gap until one is made.
        let mut p = crate::store::demo_project().unwrap();
        let end = p.duration();
        assert_eq!(next_gap(&p, Time::ZERO), None);
        assert_eq!(previous_gap(&p, end), None);
        // Remove every clip in the middle of every track: a gap opens, found from both sides.
        let (a, b) = (Time(end.0 / 3), Time(end.0 * 2 / 3));
        for t in &mut p.tracks { t.clips.retain(|c| c.end() <= a || c.start >= b); }
        let gaps = gap_starts(&p);
        assert!(!gaps.is_empty());
        let first = gaps[0];
        assert!(first >= Time::ZERO && first <= a, "{first:?}");
        assert_eq!(next_gap(&p, Time::ZERO), Some(first));
        assert_eq!(previous_gap(&p, end), gaps.last().copied());
        assert_eq!(next_gap(&p, end), None);
    }
}
