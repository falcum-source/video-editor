//! The J, K and L keys of a shuttle (as in Premiere), as in Core/Sources/EditorCore/Shuttle.swift: L plays forward,
//! J backward, K stops.

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ShuttleKey { Forward, Backward, Stop }

/// The fastest shuttle speed, either way.
pub const FASTEST_SHUTTLE: f64 = 8.0;

/// The playing rate after a key press, from the rate now (0: stopped; negative: backward). Pressing the key of the
/// way it already plays doubles the speed (1×, 2×, 4×, 8×); the other way's key turns it round at 1×; K stops.
pub fn shuttle_rate(current: f64, key: ShuttleKey) -> f64 {
    let current = if current.is_finite() { current } else { 0.0 };
    match key {
        ShuttleKey::Stop => 0.0,
        ShuttleKey::Forward => if current >= 1.0 { (current * 2.0).min(FASTEST_SHUTTLE) } else { 1.0 },
        ShuttleKey::Backward => if current <= -1.0 { (current * 2.0).max(-FASTEST_SHUTTLE) } else { -1.0 },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn l_doubles_j_turns_round_k_stops() {
        let mut rate = 0.0;
        for want in [1.0, 2.0, 4.0, 8.0, 8.0] { rate = shuttle_rate(rate, ShuttleKey::Forward); assert_eq!(rate, want); }
        assert_eq!(shuttle_rate(rate, ShuttleKey::Backward), -1.0);
        assert_eq!(shuttle_rate(-4.0, ShuttleKey::Backward), -8.0);
        assert_eq!(shuttle_rate(-8.0, ShuttleKey::Backward), -8.0);
        assert_eq!(shuttle_rate(0.5, ShuttleKey::Forward), 1.0);
        assert_eq!(shuttle_rate(f64::NAN, ShuttleKey::Backward), -1.0);
        assert_eq!(shuttle_rate(4.0, ShuttleKey::Stop), 0.0);
    }
}
