//! The analysis panels together, as the editor screen holds them: the Captions and Proxies tabs of the right panel,
//! the Stabilise, Tracking and Reverse cards under a video clip's Effect Controls, the tracking box over the preview,
//! the proxies the preview plays, and the menu actions that reach them. Jobs are picked up every frame, so they
//! finish while their panel is hidden.

use super::shortcuts::Action;
use super::{captions, proxies, reframe, reverse, stabilize, tracking, widgets};
use crate::editor::Editor;
use editor_core::{Id, MediaKind};
use std::collections::HashMap;
use std::path::PathBuf;

/// A tab of the right panel that isn't Effect Controls or Color.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tab { Captions, Proxies, Transcript }

#[derive(Default)]
pub struct AnalysisPanels {
    pub captions: captions::CaptionsPanel,
    pub proxies: proxies::ProxiesPanel,
    pub stabilize: stabilize::StabilizePanel,
    pub tracking: tracking::TrackingPanel,
    pub reframe: reframe::ReframePanel,
    pub essential: super::essential_sound::EssentialSound,
    pub reverse: reverse::ReversePanel,
    pub detect: super::detect::DetectPanels,
    pub transcript: super::transcript_panel::TranscriptPanel,
    /// The right panel's tab when it is one of these (None: Effect Controls or Color).
    pub tab: Option<Tab>,
}

/// The actions these panels carry out.
pub const ACTIONS: [Action; 14] = [Action::DetectBeats, Action::SplitAtScenes, Action::RemoveSilences, Action::SourceShots, Action::Facecam, Action::FindHighlights, Action::AutoCaptions, Action::Stabilize, Action::TrackObject, Action::ReverseClip,
    Action::ImportSubtitles, Action::ExportSubtitles, Action::ShowCaptions, Action::ShowProxies];

impl AnalysisPanels {
    /// Every frame, before the panels are drawn: proxies follow the project, finished jobs are put in.
    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        self.proxies.sync(ctx, editor);
        self.transcript.tick(editor);
        self.captions.poll(editor);
        self.captions.export_window(ctx, editor);
        self.stabilize.poll(editor);
        self.tracking.poll();
        self.reframe.poll(editor);
        self.essential.poll(editor);
        self.reverse.poll(editor);
    }

    /// Something is being worked out in the background (for the status bar).
    pub fn busy(&self) -> Option<String> {
        let mut parts = vec![];
        if self.captions.is_busy() { parts.push("captions".to_string()); }
        if self.stabilize.is_busy() { parts.push("stabilising".to_string()); }
        if self.tracking.is_busy() { parts.push("tracking".to_string()); }
        if self.reframe.is_busy() { parts.push("reframing".to_string()); }
        if self.essential.is_busy() { parts.push("measuring loudness".to_string()); }
        if self.reverse.is_busy() { parts.push("reversing".to_string()); }
        parts.extend(self.detect.busy());
        if let Some(p) = self.transcript.progress() { parts.push(format!("listening for words {:.0}%", p * 100.0)); }
        let n = self.proxies.busy();
        if n > 0 { parts.push(format!("{n} prox{}", if n == 1 { "y" } else { "ies" })); }
        (!parts.is_empty()).then(|| format!("Working: {}", parts.join(", ")))
    }

    /// The ready proxies the preview plays instead of the originals.
    pub fn preview_files(&self, editor: &Editor) -> HashMap<Id, PathBuf> {
        editor.project().media.iter().filter(|m| m.kind == MediaKind::Video)
            .filter_map(|m| self.proxies.proxy_for(m.id).map(|p| (m.id, p))).collect()
    }

    /// Draws the chosen tab when it is one of these; false when it is Effect Controls or Color.
    pub fn tab_ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) -> bool {
        match self.tab {
            Some(Tab::Captions) => {
                let out = egui::ScrollArea::vertical().id_salt("captions-tab").auto_shrink([false, false])
                    .show(ui, |ui| captions::ui(ui, editor, &mut self.captions));
                super::widgets::fade_bottom(ui, &out);
            }
            Some(Tab::Proxies) => proxies::ui(ui, editor, &mut self.proxies),
            Some(Tab::Transcript) => self.transcript.ui(ui, editor),
            None => return false,
        }
        true
    }

    /// The cards under a clip's Effect Controls (each says when it doesn't apply to the clip).
    pub fn clip_cards(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let Some(clip) = editor.selected_clip() else { return };
        let kind = editor.project().media_item(clip.media_id).map(|m| m.kind);
        let video = kind == Some(MediaKind::Video);
        let timed = matches!(kind, Some(MediaKind::Video | MediaKind::Audio));
        if video {
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| { ui.set_width(ui.available_width()); stabilize::ui(ui, editor, &mut self.stabilize) });
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| { ui.set_width(ui.available_width()); tracking::ui(ui, editor, &mut self.tracking) });
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| { ui.set_width(ui.available_width()); reframe::ui(ui, editor, &mut self.reframe) });
        }
        if timed {
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| { ui.set_width(ui.available_width()); super::essential_sound::ui(ui, editor, &mut self.essential) });
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| { ui.set_width(ui.available_width()); reverse::ui(ui, editor, &mut self.reverse) });
        }
    }

    /// Over the preview's picture (`frame`: where the project's frame is drawn).
    pub fn preview_overlay(&mut self, ui: &mut egui::Ui, editor: &Editor, frame: egui::Rect) {
        self.tracking.overlay(ui, editor, frame);
        let captions = self.captions.current_caption_track(editor.project());
        self.captions.follow.overlay(ui, editor, frame, captions);
    }

    pub fn can(&self, a: Action, editor: &Editor) -> bool {
        let p = editor.project();
        let clip = editor.selected_clip();
        let kind = clip.and_then(|c| p.media_item(c.media_id)).map(|m| m.kind);
        let unlocked = clip.and_then(|c| p.locate(c.id)).is_some_and(|(t, _)| !p.tracks[t].locked);
        match a {
            Action::AutoCaptions => !p.is_empty() && !self.captions.is_busy(),
            Action::Stabilize | Action::TrackObject => unlocked && kind == Some(MediaKind::Video),
            Action::ReverseClip => unlocked && matches!(kind, Some(MediaKind::Video | MediaKind::Audio)) && !self.reverse.is_busy(),
            Action::DetectBeats | Action::SplitAtScenes | Action::RemoveSilences | Action::SourceShots | Action::Facecam | Action::FindHighlights => self.detect.can(a, editor),
            Action::ExportSubtitles => !p.subtitle_source_tracks().is_empty(),
            _ => true,
        }
    }

    /// Carries out one of `ACTIONS`. Gives true when the right panel should open (to show what was asked).
    pub fn run(&mut self, a: Action, editor: &mut Editor, ctx: &egui::Context) -> bool {
        match a {
            Action::AutoCaptions => {
                self.tab = Some(Tab::Captions);
                self.captions.start_auto_captions(editor);
            }
            Action::ImportSubtitles => { self.tab = Some(Tab::Captions); self.captions.ask_import(ctx); }
            Action::ExportSubtitles => { self.captions.open_subtitle_export(editor); return false; }
            Action::ShowCaptions => self.tab = Some(Tab::Captions),
            Action::ShowProxies => self.tab = Some(Tab::Proxies),
            Action::Stabilize => self.tab = None,
            Action::TrackObject => { self.tab = None; self.tracking.start_drawing(); }
            Action::ReverseClip => { self.reverse.toggle_selected(editor); return false; }
            Action::DetectBeats | Action::SplitAtScenes | Action::RemoveSilences | Action::SourceShots | Action::Facecam | Action::FindHighlights => { self.detect.open(a, editor); return false; }
            _ => return false,
        }
        true
    }

    /// For the build's screenshots (DESTINOVA_DEMO_SCENE "captions", "proxies", "analysis").
    pub fn set_up_demo(&mut self, editor: &mut Editor, scene: &str) {
        match scene {
            "captions" => { self.captions.set_up_demo(editor); self.tab = Some(Tab::Captions); }
            "proxies" => self.tab = Some(Tab::Proxies),
            "transcript" => { self.tab = Some(Tab::Transcript); self.transcript.set_up_demo(editor); }
            "detect-beats" | "detect-scenes" | "detect-silences" | "dlg-highlights" | "dlg-shots" | "dlg-facecam" => self.detect.set_up_demo(editor, scene),
            "analysis" => { self.stabilize.set_up_demo(editor); self.tracking.set_up_demo(editor); }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_actions_are_in_the_menus_lists_once() {
        for a in ACTIONS {
            assert_eq!(Action::ALL.iter().filter(|x| **x == a).count(), 1, "{a:?}");
            assert!(["File", "Clip", "Window"].contains(&a.group()), "{a:?}");
            assert!(!a.title().is_empty());
        }
        let panels = AnalysisPanels::default();
        assert_eq!(panels.tab, None);
        assert_eq!(panels.busy(), None);
    }
}
