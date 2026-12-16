//! Core/Tests/EditorCoreTests/AdaptivePreviewTests.swift, in Rust.

use editor_core::adaptive_preview::*;

/// Feeds one measurement a second from `start`, each made by `make(second)`; returns the levels after each.
fn play(policy: &mut AdaptivePreviewPolicy, start: f64, seconds: i64, make: impl Fn(i64) -> PlaybackSample) -> Vec<usize> {
    (0..seconds).map(|i| { policy.observe(&make(i), start + (i + 1) as f64); policy.level() }).collect()
}

fn sample(fps: f64, target: f64, average: f64, dropped: i64, drawn: i64) -> PlaybackSample {
    PlaybackSample { frames_per_second: fps, target_frames_per_second: target, average_render_milliseconds: average,
                     slowest_render_milliseconds: 0.0, dropped_frames: dropped, frames_drawn: drawn }
}

/// 60 fps, smooth: 4 ms a frame, nothing skipped.
fn smooth(i: i64, base: i64) -> PlaybackSample { sample(60.0, 60.0, 4.0, base, (i + 1) * 60) }

/// 60 fps wanted, 40 drawn, 20 skipped every second.
fn dropping(i: i64, since: i64) -> PlaybackSample { sample(40.0, 60.0, 14.0, (i - since + 1) * 20, (i + 1) * 40) }

fn started(t: f64) -> AdaptivePreviewPolicy {
    let mut p = AdaptivePreviewPolicy::default();
    p.playback_started(t);
    p
}

#[test]
fn smooth_playing_stays_at_full_size() {
    let mut p = started(0.0);
    let levels = play(&mut p, 0.0, 60, |i| smooth(i, 0));
    assert!(levels.iter().all(|&l| l == 0));
    assert_eq!(p.scale(), 1.0);
    assert_eq!(p.reason(), AdaptiveReason::None);
    assert_eq!(p.changed_at(), None);
}

#[test]
fn first_second_after_start_is_left_out() {
    let mut p = started(0.0);
    p.observe(&dropping(0, 0), 1.0);
    assert_eq!(p.level(), 0);
    play(&mut p, 1.0, 5, |i| smooth(i + 1, 20));
    assert_eq!(p.level(), 0);
}

#[test]
fn about_a_second_of_dropped_frames_lowers_one_level() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 3, |i| smooth(i, 0));
    p.observe(&dropping(3, 3), 4.0);
    assert_eq!(p.level(), 1);
    assert_eq!(p.reason(), AdaptiveReason::DroppedFrames);
    assert_eq!(p.changed_at(), Some(4.0));
    assert_eq!(p.scale(), 0.75);
}

#[test]
fn slow_frames_without_drops_lower_too() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 2, |i| smooth(i, 0));
    p.observe(&sample(60.0, 60.0, 21.0, 0, 180), 3.0);
    assert_eq!(p.level(), 1);
    assert_eq!(p.reason(), AdaptiveReason::SlowFrames);
}

#[test]
fn a_single_skip_is_let_pass() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 2, |i| smooth(i, 0));
    p.observe(&sample(59.0, 60.0, 5.0, 1, 179), 3.0);
    assert_eq!(p.level(), 0);
}

#[test]
fn the_measurements_just_after_a_change_are_left_out() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 1, |i| smooth(i, 0));
    p.observe(&dropping(1, 1), 2.0);
    assert_eq!(p.level(), 1);
    p.observe(&dropping(2, 1), 3.0);
    assert_eq!(p.level(), 1);
    p.observe(&dropping(3, 1), 4.0);
    assert_eq!(p.level(), 2);
}

#[test]
fn never_below_the_last_level() {
    let mut p = started(0.0);
    let levels = play(&mut p, 0.0, 30, |i| dropping(i, 0));
    assert_eq!(levels.iter().max().copied(), Some(p.max_level()));
    assert_eq!((p.level(), p.scale()), (3, 0.375));
}

#[test]
fn raised_again_after_a_calm_stretch() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 1, |i| dropping(i, 0));
    p.observe(&dropping(1, 0), 2.0);
    assert_eq!(p.level(), 1);
    let levels: Vec<usize> = (0..12).map(|i| { p.observe(&smooth(i + 2, 40), (3 + i) as f64); p.level() }).collect();
    assert_eq!((levels.first(), levels.last()), (Some(&1), Some(&0)));
    assert_eq!(p.reason(), AdaptiveReason::Recovered);
    assert_eq!(levels.iter().position(|&l| l == 0), Some(8));
}

#[test]
fn no_raise_without_headroom() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 2, |i| dropping(i, 0));
    assert_eq!(p.level(), 1);
    play(&mut p, 2.0, 60, |i| sample(60.0, 60.0, 12.0, 40, (i + 3) * 60));
    assert_eq!(p.level(), 1);
}

#[test]
fn no_flapping_on_a_borderline_timeline() {
    let mut p = started(0.0);
    let (mut t, mut dropped, mut drawn) = (0.0, 0, 0);
    let mut levels = vec![];
    for _ in 0..400 {
        t += 1.0;
        if p.level() == 0 {
            dropped += 20; drawn += 40;
            p.observe(&sample(40.0, 60.0, 15.0, dropped, drawn), t);
        } else {
            drawn += 60;
            p.observe(&sample(60.0, 60.0, 5.0, dropped, drawn), t);
        }
        levels.push(p.level());
    }
    let changes = |l: &[usize]| l.windows(2).filter(|w| w[0] != w[1]).count();
    assert!(changes(&levels) <= 18);
    assert!(changes(&levels[200..]) <= 7);
    assert!(levels.iter().filter(|&&l| l == 1).count() > 300);
    assert_eq!(p.current_raise_after(), 64.0);
    assert_eq!(levels.iter().max(), Some(&1));
}

#[test]
fn the_wait_shrinks_again_after_a_raise_that_held() {
    let mut p = started(0.0);
    let (mut t, mut dropped, mut drawn) = (0.0, 0, 0);
    let mut step = |p: &mut AdaptivePreviewPolicy, bad: bool| {
        t += 1.0;
        if bad { dropped += 20; drawn += 40; } else { drawn += 60; }
        p.observe(&sample(if bad { 40.0 } else { 60.0 }, 60.0, if bad { 15.0 } else { 5.0 }, dropped, drawn), t);
    };
    step(&mut p, false); step(&mut p, true);
    assert_eq!(p.level(), 1);
    while p.level() == 1 { step(&mut p, false); }
    step(&mut p, false); step(&mut p, true);
    assert_eq!(p.level(), 1);
    assert_eq!(p.current_raise_after(), 16.0);
    while p.level() == 1 { step(&mut p, false); }
    for _ in 0..30 { step(&mut p, false); }
    step(&mut p, true);
    assert_eq!(p.level(), 1);
    assert_eq!(p.current_raise_after(), 8.0);
}

#[test]
fn counters_starting_again_are_no_drops() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 3, |i| sample(60.0, 60.0, 4.0, 50, (i + 1) * 60));
    p.observe(&sample(60.0, 60.0, 4.0, 0, 60), 4.0);
    assert_eq!(p.level(), 0);
    p.observe(&sample(40.0, 60.0, 4.0, 20, 40), 5.0);
    assert_eq!(p.level(), 1);
}

#[test]
fn unknown_rate_changes_nothing() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 10, |_| sample(10.0, 0.0, 90.0, 0, 0));
    assert_eq!(p.level(), 0);
}

#[test]
fn stopping_forgets_what_was_counted() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 1, |i| dropping(i, 0));
    p.observe(&dropping(1, 0), 2.0);
    assert_eq!(p.level(), 1);
    play(&mut p, 3.0, 5, |i| smooth(i + 2, 40));
    p.playback_stopped();
    p.playback_started(100.0);
    play(&mut p, 100.0, 6, |i| smooth(i + 8, 40));
    assert_eq!(p.level(), 1);
    play(&mut p, 106.0, 4, |i| smooth(i + 14, 40));
    assert_eq!(p.level(), 0);
}

#[test]
fn heat_sets_a_lowest_level() {
    let mut p = AdaptivePreviewPolicy::default();
    assert!(!p.set_conditions(DeviceHeat::Fair, false, 1.0));
    assert_eq!(p.level(), 0);
    assert!(!p.pauses_background_work());
    assert!(p.set_conditions(DeviceHeat::Serious, false, 2.0));
    assert_eq!((p.level(), p.reason()), (1, AdaptiveReason::Heat));
    assert!(p.pauses_background_work());
    assert!(p.set_conditions(DeviceHeat::Critical, false, 3.0));
    assert_eq!(p.level(), 2);
    assert!(p.set_conditions(DeviceHeat::Nominal, false, 4.0));
    assert_eq!((p.level(), p.reason()), (0, AdaptiveReason::ConditionsEased));
    assert!(!p.pauses_background_work());
}

#[test]
fn cooling_down_keeps_what_the_playing_needs() {
    let mut p = started(0.0);
    play(&mut p, 0.0, 2, |i| dropping(i, 0));
    assert_eq!(p.level(), 1);
    p.set_conditions(DeviceHeat::Critical, false, 3.0);
    assert_eq!(p.level(), 2);
    p.set_conditions(DeviceHeat::Nominal, false, 4.0);
    assert_eq!((p.level(), p.performance_level()), (1, 1));
}

#[test]
fn calm_under_a_floor_does_not_raise_the_playings_level() {
    let mut p = started(0.0);
    p.set_conditions(DeviceHeat::Serious, false, 0.0);
    play(&mut p, 0.0, 60, |i| smooth(i, 0));
    assert_eq!((p.level(), p.performance_level()), (1, 0));
    play(&mut p, 60.0, 1, |i| dropping(i + 60, 60));
    assert_eq!((p.level(), p.performance_level()), (2, 2));
}

#[test]
fn low_power_mode() {
    let mut p = AdaptivePreviewPolicy::default();
    assert!(p.set_conditions(DeviceHeat::Nominal, true, 1.0));
    assert_eq!((p.level(), p.reason()), (1, AdaptiveReason::LowPower));
    assert!(!p.pauses_background_work());
    assert!(!p.set_conditions(DeviceHeat::Nominal, true, 2.0));
    assert!(p.set_conditions(DeviceHeat::Nominal, false, 3.0));
    assert_eq!(p.level(), 0);
}

#[test]
fn memory_warning_holds_a_level_down_for_a_while() {
    let mut p = AdaptivePreviewPolicy::default();
    assert!(p.memory_warning(10.0));
    assert_eq!((p.level(), p.reason()), (1, AdaptiveReason::Memory));
    assert!(!p.tick(30.0));
    assert_eq!(p.level(), 1);
    assert!(!p.memory_warning(30.0));
    assert!(!p.tick(45.0));
    assert!(p.tick(60.0));
    assert_eq!((p.level(), p.reason()), (0, AdaptiveReason::ConditionsEased));
    assert_eq!(p.memory_held_until(), None);
}

#[test]
fn floors_together() {
    let mut p = AdaptivePreviewPolicy::default();
    p.set_conditions(DeviceHeat::Serious, true, 0.0);
    p.memory_warning(0.0);
    assert_eq!(p.level(), 1);
    p.set_conditions(DeviceHeat::Nominal, true, 1.0);
    assert_eq!(p.level(), 1);
    p.set_conditions(DeviceHeat::Nominal, false, 2.0);
    assert_eq!(p.level(), 1, "the memory hold is still on");
    p.tick(31.0);
    assert_eq!(p.level(), 0);
}

#[test]
fn cache_budget_scales_with_the_device() {
    let gb: u64 = 1 << 30;
    let (small, ipad, big, huge) = (CacheBudget::for_device(3 * gb), CacheBudget::for_device(8 * gb),
                                    CacheBudget::for_device(16 * gb), CacheBudget::for_device(64 * gb));
    assert!(small.total() < ipad.total() && ipad.total() <= big.total());
    assert_eq!(big, huge);
    for (budget, memory) in [(small, 3 * gb), (ipad, 8 * gb), (big, 16 * gb)] { assert!(budget.total() <= memory / 7); }
    let tiny = CacheBudget::for_device(512 << 20);
    assert!(tiny.stills >= 64 << 20 && tiny.thumbnails >= 24 << 20);
}
