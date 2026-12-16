//! Effect Controls with several clips selected: what the clips share is shown once (an effect counts when every
//! selected clip has one of its kind, matched in order), a value that differs shows "—" until it is changed, and a
//! change goes to every selected clip inside the one edit (so one undo step, and one drag).
//!
//! Animated values: each clip does what the first (shown) clip does: a clip with keyframes on that value gets a
//! keyframe at the playhead, a clip without gets its plain value.

use super::keyframes::Target;
use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{Clip, EditError, Id, Project, Time};

/// What a row of Effect Controls changes, besides the clip's animatable targets.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Slot { Target(Target), FadeIn, FadeOut, Speed }

impl Slot {
    /// The slot a row stands for: its animated target, or by name for the plain ones.
    pub fn of(anim: Option<Target>, name: &str) -> Option<Slot> {
        match (anim, name) {
            (Some(t @ (Target::Property(_) | Target::Effect { .. })), _) => Some(Slot::Target(t)),
            (None, "Fade in") => Some(Slot::FadeIn),
            (None, "Fade out") => Some(Slot::FadeOut),
            (None, "Speed") => Some(Slot::Speed),
            _ => None,
        }
    }
}

/// The effect of `other` that matches `effect` of `primary`: the same kind, the same place among that kind's effects.
pub fn matching_effect(primary: &Clip, effect: Id, other: &Clip) -> Option<Id> {
    let list = looks::effects(primary);
    let (index, kind) = list.iter().enumerate().find_map(|(i, e)| e.as_ref().filter(|e| e.id == effect).map(|e| (i, e.kind.clone())))?;
    let rank = list[..index].iter().flatten().filter(|e| e.kind == kind).count();
    looks::effects(other).into_iter().flatten().filter(|e| e.kind == kind).nth(rank).map(|e| e.id)
}

/// The selected clips besides the first, as clips.
fn others<'a>(p: &'a Project, ids: &[Id]) -> Vec<&'a Clip> { ids.iter().skip(1).filter_map(|&id| p.clip(id)).collect() }

/// Which of the first clip's effects every other selected clip has too (their places in the first clip's list).
pub fn shared_effects(p: &Project, ids: &[Id]) -> Vec<usize> {
    let Some(first) = ids.first().and_then(|&id| p.clip(id)) else { return vec![] };
    let rest = others(p, ids);
    looks::effects(first).iter().enumerate()
        .filter(|(_, e)| e.as_ref().is_some_and(|e| rest.iter().all(|o| matching_effect(first, e.id, o).is_some())))
        .map(|(i, _)| i).collect()
}

/// A clip's value for a slot, in the rows' own units (the first clip's effect ids stand in for the others').
fn read(first: &Clip, slot: Slot, clip: &Clip, playhead: Time) -> Option<f64> {
    match slot {
        Slot::Target(Target::Property(prop)) => Some(looks::clip_value(clip, prop, playhead) * Target::Property(prop).display_factor()),
        Slot::Target(Target::Effect { effect, key }) => {
            let id = if clip.id == first.id { effect } else { matching_effect(first, effect, clip)? };
            looks::effects(clip).into_iter().flatten().find(|e| e.id == id).map(|e| e.value(key, clip.source_time(playhead)))
        }
        Slot::Target(_) => None,
        Slot::FadeIn => Some(clip.fade_in.as_seconds()),
        Slot::FadeOut => Some(clip.fade_out.as_seconds()),
        Slot::Speed => Some(clip.speed * 100.0),
    }
}

/// Whether the selected clips don't all have the same value for the slot (to the precision it is shown with).
pub fn is_mixed(p: &Project, ids: &[Id], slot: Slot, playhead: Time) -> bool {
    let Some(first) = ids.first().and_then(|&id| p.clip(id)) else { return false };
    let Some(v) = read(first, slot, first, playhead) else { return false };
    others(p, ids).iter().filter_map(|o| read(first, slot, o, playhead)).any(|x| (x - v).abs() > 1e-6)
}

/// Sets the value (in the rows' units) on the clips after the first, as part of the edit that set it on the first.
pub fn set_others(p: &mut Project, ids: &[Id], slot: Slot, value: f64, playhead: Time) {
    let Some(first) = ids.first().and_then(|&id| p.clip(id)).cloned() else { return };
    for &id in ids.iter().skip(1) {
        let Some(clip) = p.clip(id).cloned() else { continue };
        let _: Result<(), EditError> = match slot {
            Slot::Target(t @ Target::Property(prop)) => looks::set_clip_value(p, prop, id, value / t.display_factor(), playhead),
            Slot::Target(Target::Effect { effect, key }) => match matching_effect(&first, effect, &clip) {
                Some(e) => {
                    let animated = looks::effects(&clip).into_iter().flatten().find(|x| x.id == e).is_some_and(|x| !x.keys(key).is_empty());
                    looks::set_effect_parameter(p, key, e, id, value, animated.then_some(playhead))
                }
                None => Ok(()),
            },
            Slot::Target(_) => Ok(()),
            Slot::FadeIn => p.adjust(id, |c| c.fade_in = Time::seconds(value)),
            Slot::FadeOut => p.adjust(id, |c| c.fade_out = Time::seconds(value)),
            Slot::Speed => p.set_speed(id, value / 100.0).map(|_| ()),
        };
    }
}

/// What can be done to an effect card as a whole.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum CardAction { Remove, Enable(bool) }

/// The same action on the matching effect of every other selected clip.
pub fn card_action_others(p: &mut Project, ids: &[Id], effect: Id, action: CardAction) {
    let Some(first) = ids.first().and_then(|&id| p.clip(id)).cloned() else { return };
    for &id in ids.iter().skip(1) {
        let Some(clip) = p.clip(id).cloned() else { continue };
        let Some(e) = matching_effect(&first, effect, &clip) else { continue };
        let _ = match action {
            CardAction::Remove => looks::remove_effect(p, e, id),
            CardAction::Enable(on) => looks::set_effect_enabled(p, e, id, on),
        };
    }
}

/// The selected clips, first the shown one.
pub fn selected(editor: &Editor) -> Vec<Id> { editor.selected_ids() }

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::TrackKind;

    fn two_clips_with_blur() -> (Editor, Vec<Id>) {
        let mut editor = Editor::new(std::env::temp_dir().join(format!("destinova-multi-{}", Id::new())), crate::store::demo_project().unwrap(),
            crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let ids: Vec<Id> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| t.clips.iter().map(|c| c.id)).take(2).collect();
        let blur = looks::EFFECT_KINDS.iter().find(|k| k.raw == "gaussianBlur").unwrap();
        for &id in &ids { assert!(editor.edit("Add effect", |p| looks::add_effect(p, blur, id).map(|_| ()))); }
        editor.set_selection(Some(ids[0]), vec![ids[1]]);
        (editor, ids)
    }

    #[test]
    fn a_value_that_differs_is_mixed_until_it_is_changed_on_all_the_clips_in_one_undo_step() {
        let (mut editor, ids) = two_clips_with_blur();
        let first = editor.project().clip(ids[0]).unwrap().clone();
        let effect = looks::effects(&first)[0].as_ref().unwrap().id;
        let slot = Slot::Target(Target::Effect { effect, key: "radius" });
        let selected = editor.selected_ids();
        assert_eq!(selected, ids);
        assert!(!is_mixed(editor.project(), &selected, slot, Time::ZERO), "both start at the default");
        // A different radius on the second clip only.
        let second_effect = matching_effect(&first, effect, editor.project().clip(ids[1]).unwrap()).unwrap();
        assert!(editor.edit("Radius", |p| looks::set_effect_parameter(p, "radius", second_effect, ids[1], 40.0, None)));
        assert!(is_mixed(editor.project(), &selected, slot, Time::ZERO), "the radius differs between the clips");
        // One change to the shown clip reaches both, in one undo step.
        let before = editor.undo_names().len();
        let playhead = editor.playhead();
        assert!(editor.edit("Radius", |p| { looks::set_effect_parameter(p, "radius", effect, ids[0], 25.0, None)?; set_others(p, &selected, slot, 25.0, playhead); Ok(()) }));
        assert_eq!(editor.undo_names().len(), before + 1, "one undo step");
        assert!(!is_mixed(editor.project(), &selected, slot, Time::ZERO));
        for &id in &ids {
            let c = editor.project().clip(id).unwrap();
            assert_eq!(looks::effects(c).into_iter().flatten().next().unwrap().value("radius", Time::ZERO), 25.0);
        }
        editor.undo();
        assert!(is_mixed(editor.project(), &selected, slot, Time::ZERO), "undo puts both back");
    }

    #[test]
    fn only_the_effects_every_selected_clip_has_are_shared_and_toggles_reach_all() {
        let (mut editor, ids) = two_clips_with_blur();
        let sharp = looks::EFFECT_KINDS.iter().find(|k| k.raw == "sharpen").unwrap();
        assert!(editor.edit("Add effect", |p| looks::add_effect(p, sharp, ids[0]).map(|_| ())));
        let selected = editor.selected_ids();
        let shared = shared_effects(editor.project(), &selected);
        assert_eq!(shared, vec![0], "the sharpen is only on one clip");
        let first = editor.project().clip(ids[0]).unwrap().clone();
        let blur = looks::effects(&first)[0].as_ref().unwrap().id;
        assert!(editor.edit("Toggle effect", |p| { looks::set_effect_enabled(p, blur, ids[0], false)?; card_action_others(p, &selected, blur, CardAction::Enable(false)); Ok(()) }));
        for &id in &ids {
            assert!(!looks::effects(editor.project().clip(id).unwrap()).into_iter().flatten().find(|e| e.kind == "gaussianBlur").unwrap().enabled);
        }
        assert!(editor.project().problems().is_empty());
    }

    #[test]
    fn plain_values_reach_every_clip() {
        let (mut editor, ids) = two_clips_with_blur();
        let selected = editor.selected_ids();
        let playhead = Time::ZERO;
        assert!(editor.edit("Fade in", |p| { p.adjust(ids[0], |c| c.fade_in = Time::seconds(0.5))?; set_others(p, &selected, Slot::FadeIn, 0.5, playhead); Ok(()) }));
        assert!(ids.iter().all(|&id| editor.project().clip(id).unwrap().fade_in == Time::seconds(0.5)));
        assert!(!is_mixed(editor.project(), &selected, Slot::FadeIn, playhead));
        let _ = ClipProperty::Opacity;
    }
}
