//! The menu bar along the top of the window: File, Edit, Clip, Sequence, View, Window and Help. Every item shows its
//! shortcut (from `shortcuts`), is greyed out when it can't be used now, and gives back the same `Action` the
//! buttons, keys and right-click menus use, so each command is carried out in one place.

use super::layout::PreviewQuality;
use super::shortcuts::{self, Action};
use super::{theme, widgets};
use std::collections::HashMap;

/// What the menus need to know this frame: which actions can be used, which are on, and better words for some
/// ("Undo Move").
#[derive(Default)]
pub struct MenuState {
    pub enabled: HashMap<Action, bool>,
    pub checked: HashMap<Action, bool>,
    pub labels: HashMap<Action, String>,
    pub quality: Option<PreviewQuality>,
    /// Window → Workspaces: every workspace's name, and the one in use.
    pub workspaces: Vec<String>,
    pub workspace: usize,
    /// The timeline's look, for the check marks in View > Timeline (None: no timeline to change).
    pub look: Option<super::timeline::look::TimelineLook>,
}

/// What was chosen in the menus.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Chosen {
    Action(Action),
    Quality(PreviewQuality),
    /// A workspace, by its place in `MenuState::workspaces`.
    Workspace(usize),
    /// A choice from View > Timeline.
    Look(super::timeline::look::LookChange),
}

impl MenuState {
    fn enabled(&self, a: Action) -> bool { self.enabled.get(&a).copied().unwrap_or(false) }
}

/// One item: its words, its keys, on or off.
fn item(ui: &mut egui::Ui, s: &MenuState, a: Action, out: &mut Option<Chosen>) {
    let label = s.labels.get(&a).cloned().unwrap_or_else(|| a.title().to_string());
    let keys = shortcuts::text(a);
    let chosen = match s.checked.get(&a) {
        Some(&on) => widgets::menu_check(ui, &label, &keys, on),
        None => widgets::menu_item(ui, &label, &keys, s.enabled(a)),
    };
    if chosen { *out = Some(Chosen::Action(a)); }
}

fn items(ui: &mut egui::Ui, s: &MenuState, list: &[Option<Action>], out: &mut Option<Chosen>) {
    ui.set_min_width(300.0);
    for a in list {
        match a {
            Some(Action::GetCutoutModels) if !crate::analysis::model_download::OFFERED => {}
            Some(a) => item(ui, s, *a, out),
            None => { ui.separator(); }
        }
    }
}

/// The editor's menu bar. Gives what was chosen, if anything.
pub fn bar(ui: &mut egui::Ui, s: &MenuState) -> Option<Chosen> {
    use Action::*;
    let mut out = None;
    let o = &mut out;
    egui::MenuBar::new().style(bar_style).ui(ui, |ui| {
        title(ui, "File", |ui| items(ui, s, &[Some(NewProject), Some(NewSequence), Some(OpenProject), None, Some(Save), None, Some(Import),
            Some(ImportProject), Some(ImportSubtitles), Some(RelinkMedia), Some(Export), Some(ExportQueue), Some(ExportFrame), Some(ExportGif), Some(ExportForEditors), Some(ExportChapters), Some(ExportSubtitles), None, Some(ProjectSettings), Some(ArchiveProject), Some(Versions), Some(Caches), None,
            Some(CloseProject), None, Some(Exit)], o));
        title(ui, "Edit", |ui| items(ui, s, &[Some(Undo), Some(Redo), None, Some(Cut), Some(Copy), Some(Paste), Some(PasteInsert), Some(PasteAttributes), Some(RemoveAttributes), None,
            Some(Delete), Some(RippleDelete), None, Some(SelectAll), Some(Deselect), None, Some(Preferences)], o));
        title(ui, "Clip", |ui| items(ui, s, &[Some(Split), Some(SplitAll), None, Some(RippleTrimPrevious),
            Some(RippleTrimNext), None, Some(Speed), Some(Duplicate), None, Some(DetachAudio), Some(Unlink), None,
            Some(AddTransition), Some(AddAudioTransition), Some(AddTitle), None, Some(Nest), Some(Unnest), Some(OpenCompound),
            Some(AddAdjustmentLayer), Some(CreateMulticam), None, Some(DetectBeats), Some(ClearBeats), Some(SplitAtScenes), Some(RemoveSilences), Some(SoundReview), Some(SourceShots), Some(Facecam), Some(FindHighlights), Some(AutoDuck), Some(ReduceNoise), Some(RemixMusic), Some(PrepareRemoveBackground), Some(GetCutoutModels), None, Some(AutoCaptions), Some(Stabilize),
            Some(TrackObject), Some(ReverseClip), None, Some(InsertSource), Some(OverwriteSource), Some(MakeSubclip), None, Some(Group), Some(Ungroup),
            Some(PipLayout), Some(ReplaceClip)], o));
        title(ui, "Sequence", |ui| {
            // Grouped into submenus so the menu fits on a 1080p screen, as Premiere's Sequence and Marker menus do.
            items(ui, s, &[Some(ProjectSettings), None, Some(AddVideoTrack), Some(AddAudioTrack), None, Some(RenderInToOut),
                Some(RenderSelection), Some(RenderAll), Some(DeleteRenderFiles), Some(BackgroundRender), None, Some(Lift), Some(Extract),
                Some(CloseGaps), Some(ExtendEdit), Some(TrimMode), None, Some(VoiceOver), Some(ReframeSequence)], o);
            ui.separator();
            widgets::submenu(ui, "Markers", |ui| items(ui, s, &[Some(AddMarker), Some(AddChapterMarker), Some(AddRangeMarker), None,
                Some(NextMarker), Some(PreviousMarker), None, Some(RemoveMarker), Some(ClearAllMarkers)], o));
            widgets::submenu(ui, "In and out", |ui| items(ui, s, &[Some(MarkIn), Some(MarkOut), Some(MarkClip), Some(MarkSelection), None,
                Some(GoToIn), Some(GoToOut), None, Some(ClearIn), Some(ClearOut), Some(ClearInOut)], o));
            widgets::submenu(ui, "Clip", |ui| items(ui, s, &[Some(ToggleClipEnabled), Some(RenameClip), Some(SelectClipAtPlayhead), None,
                Some(MatchFrame), Some(ReverseMatchFrame), Some(RevealInBin), None, Some(NudgeClipBack), Some(NudgeClipForward),
                Some(NudgeClipBackFive), Some(NudgeClipForwardFive)], o));
            widgets::submenu(ui, "Go to", |ui| items(ui, s, &[Some(NextEdit), Some(PreviousEdit), None, Some(NextGap), Some(PreviousGap)], o));
            widgets::submenu(ui, "Timeline follows playhead", |ui| items(ui, s, &[Some(FollowPage), Some(FollowSmooth), Some(FollowNone)], o));
            widgets::submenu(ui, "Playback", |ui| items(ui, s, &[Some(PlayPause), Some(PlayAround), Some(Stop), Some(ShuttleBack), Some(ShuttleForward),
                None, Some(FrameBack), Some(FrameForward), Some(FiveFramesBack), Some(FiveFramesForward), None, Some(GoToStart),
                Some(GoToEnd), None, Some(AudioScrubbing)], o));
            widgets::submenu(ui, "Tools", |ui| items(ui, s, &[Some(ToolSelect), Some(ToolRazor), Some(ToolRipple), Some(ToolRoll),
                Some(ToolSlip), Some(ToolSlide)], o));
            ui.separator();
            items(ui, s, &[Some(ZoomIn), Some(ZoomOut), Some(ZoomFit), None, Some(ToggleSnap), Some(SnapToBeats), Some(RemixTrim), None, Some(CloseCompound)], o);
        });
        title(ui, "View", |ui| {
            items(ui, s, &[Some(TogglePlaybackStats)], o);
            if let Some(current) = s.quality {
                widgets::submenu(ui, "Preview quality", |ui| {
                    ui.set_min_width(140.0);
                    for q in PreviewQuality::ALL {
                        if widgets::menu_check(ui, q.title(), "", q == current) { *o = Some(Chosen::Quality(q)); }
                    }
                });
            }
            if let Some(look) = s.look {
                use super::timeline::look::*;
                widgets::submenu(ui, "Timeline", |ui| {
                    ui.set_min_width(180.0);
                    widgets::menu_heading(ui, "Clip pictures");
                    for c in ClipPictures::ALL { if widgets::menu_check(ui, c.title(), "", look.pictures == c) { *o = Some(Chosen::Look(LookChange::Pictures(c))); } }
                    ui.separator();
                    widgets::menu_heading(ui, "Waveform");
                    for c in WaveStyle::ALL { if widgets::menu_check(ui, c.title(), "", look.wave == c) { *o = Some(Chosen::Look(LookChange::Wave(c))); } }
                    ui.separator();
                    widgets::menu_heading(ui, "Track height");
                    for c in TrackSize::ALL { if widgets::menu_check(ui, c.title(), "", look.size == c) { *o = Some(Chosen::Look(LookChange::Size(c))); } }
                    ui.separator();
                    widgets::menu_heading(ui, "Clips show");
                    if widgets::menu_check(ui, "Names", "", look.names) { *o = Some(Chosen::Look(LookChange::Names(!look.names))); }
                    if widgets::menu_check(ui, "Label colours", "", look.label_colours) { *o = Some(Chosen::Look(LookChange::LabelColours(!look.label_colours))); }
                    if widgets::menu_check(ui, "Effects badges", "", look.badges) { *o = Some(Chosen::Look(LookChange::Badges(!look.badges))); }
                });
            }
            items(ui, s, &[None, Some(FullScreen)], o);
        });
        title(ui, "Window", |ui| {
            ui.set_min_width(300.0);
            widgets::submenu(ui, "Workspaces", |ui| {
                ui.set_min_width(260.0);
                let built_in = [(WorkspaceEditing, "Editing"), (WorkspaceColor, "Color"), (WorkspaceAudio, "Audio"), (WorkspaceEffects, "Effects")];
                for (i, name) in s.workspaces.iter().enumerate() {
                    let keys = built_in.iter().find(|(_, n)| n == name).map(|(a, _)| shortcuts::text(*a)).unwrap_or_default();
                    if widgets::menu_check(ui, name, &keys, i == s.workspace) { *o = Some(Chosen::Workspace(i)); }
                }
                items(ui, s, &[None, Some(ResetLayout), Some(SaveWorkspace)], o);
            });
            ui.separator();
            // The panels, as Premiere lists them; ticked when they show in front.
            items(ui, s, &[Some(ToggleProjectPanel), Some(ToggleEffectsPanel), Some(ToggleMarkersPanel), Some(ToggleHistoryPanel), Some(ToggleSourcePanel), Some(ToggleProgramPanel), Some(ToggleTimelinePanel),
                Some(ToggleControlsPanel), Some(ToggleColorPanel), Some(ToggleMixer), Some(ToggleScopesPanel), Some(ShowCaptions),
                Some(ShowProxies), Some(ShowTranscript), Some(ShowTemplates), Some(ShowLibrary), None, Some(ToggleMulticamView), Some(MaximizePanel), Some(ProgramOutput), None, Some(CommandPalette)], o);
        });
        title(ui, "Help", |ui| items(ui, s, &[Some(GettingStarted), Some(Shortcuts), Some(CheckUpdates), None, Some(About)], o));
    });
    out
}

/// The start page's menu bar: only what applies without a project open.
pub fn start_bar(ui: &mut egui::Ui) -> Option<Action> {
    use Action::*;
    let mut s = MenuState::default();
    for a in [NewProject, OpenProject, ImportProject, OpenArchive, Exit, FullScreen, Shortcuts, CheckUpdates, About] { s.enabled.insert(a, true); }
    let mut out = None;
    let o = &mut out;
    egui::MenuBar::new().style(bar_style).ui(ui, |ui| {
        title(ui, "File", |ui| items(ui, &s, &[Some(NewProject), Some(OpenProject), Some(ImportProject), Some(OpenArchive), None, Some(Exit)], o));
        title(ui, "View", |ui| items(ui, &s, &[Some(FullScreen)], o));
        title(ui, "Help", |ui| items(ui, &s, &[Some(GettingStarted), Some(Shortcuts), Some(CheckUpdates), None, Some(About)], o));
    });
    match out { Some(Chosen::Action(a)) => Some(a), _ => None }
}

/// The look of the menu bar's own titles (File, Edit…): plain words with no box, a grey band while hovered, the blue
/// band of a hovered menu row while their menu is open, so it reads as one piece with the menu under it.
fn bar_style(style: &mut egui::Style) {
    egui::containers::menu::menu_style(style);
    style.spacing.button_padding = egui::vec2(8.0, 3.0);
    style.spacing.item_spacing.x = 1.0;
    style.visuals.override_text_color = None;
    style.visuals.selection.bg_fill = *theme::HIGHLIGHT;
    style.visuals.selection.stroke = egui::Stroke::new(1.0_f32, egui::Color32::WHITE);
    let w = &mut style.visuals.widgets;
    w.inactive.fg_stroke.color = *theme::TEXT;
    w.hovered.weak_bg_fill = *theme::HOVER;
    w.hovered.fg_stroke.color = egui::Color32::WHITE;
    w.active.weak_bg_fill = *theme::PRESSED;
    w.open.weak_bg_fill = *theme::HIGHLIGHT;
    w.open.fg_stroke.color = egui::Color32::WHITE;
    for state in [&mut w.inactive, &mut w.hovered, &mut w.active, &mut w.open] { state.corner_radius = egui::CornerRadius::same(theme::RADIUS - 1); }
}

/// A title in the menu bar (File, Edit…) that opens its menu, lit while the menu is open.
fn title<R>(ui: &mut egui::Ui, text: &str, content: impl FnOnce(&mut egui::Ui) -> R) {
    let open = egui::Popup::is_id_open(ui.ctx(), ui.next_auto_id().with("popup"));
    egui::containers::menu::MenuButton::from_button(egui::Button::new(text).selected(open)).ui(ui, content);
}

/// The frame of the menu bar: the window's darkest colour.
pub fn frame() -> egui::Frame {
    egui::Frame::new().fill(*theme::BG).inner_margin(egui::Margin { left: 8, right: 10, top: 0, bottom: 0 })
}

/// The app's mark at the left of the menu bar (a small tile with the film icon, and the name), which is also the
/// way home: a click goes back to the project list (the project is already saved), as the iPad's Back to projects.
/// File ▸ Close project and Ctrl+Shift+W do the same. Gives true when clicked.
pub fn home_button(ui: &mut egui::Ui) -> bool {
    let name = "Destinova Studio";
    let font = theme::bold(theme::TEXT_SIZE + 0.5);
    let name_width = ui.fonts_mut(|f| f.layout_no_wrap(name.into(), font.clone(), egui::Color32::WHITE).size().x);
    let (rect, r) = ui.allocate_exact_size(egui::vec2(6.0 + 22.0 + 6.0 + name_width + 8.0, 26.0), egui::Sense::click());
    let r = r.on_hover_text("Home: back to your projects (Ctrl+Shift+W). Everything is already saved.");
    let p = ui.painter();
    if r.hovered() { p.rect_filled(rect, theme::RADIUS, *theme::HOVER); }
    let tile = egui::Rect::from_center_size(egui::pos2(rect.min.x + 6.0 + 11.0, rect.center().y), egui::vec2(22.0, 22.0));
    p.rect_filled(tile, theme::RADIUS + 1, theme::ACCENT_DIM);
    p.rect_stroke(tile, theme::RADIUS + 1, egui::Stroke::new(1.0_f32, egui::Color32::from_rgb(52, 92, 140)), egui::StrokeKind::Inside);
    p.text(tile.center(), egui::Align2::CENTER_CENTER, crate::ui::icons::FILM, egui::FontId::proportional(13.0), theme::ACCENT);
    p.text(egui::pos2(tile.max.x + 6.0, rect.center().y), egui::Align2::LEFT_CENTER, name, font, egui::Color32::WHITE);
    if r.hovered() { ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand); }
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Home: back to projects"));
    ui.add_space(6.0);
    r.clicked()
}

/// The attribution CC BY 4.0 asks for, for the speaker model (who says what, in automatic captions).
pub const WESPEAKER_ATTRIBUTION: &str = "Speaker detection uses the WeSpeaker ResNet34 r-vector model (voxceleb_resnet34_LM) by the WeSpeaker \
project (H. Wang et al., \"WeSpeaker: A research and production oriented speaker embedding learning toolkit\", 2023), \
licensed CC BY 4.0 (creativecommons.org/licenses/by/4.0), used unchanged; trained on VoxCeleb2 (J. S. Chung, A. Nagrani, \
A. Zisserman, 2018; CC BY 4.0). WeSpeaker's code is Apache 2.0.";

/// Each model the app can download, once, with its licence (from analysis/model_download).
pub fn model_credits() -> Vec<(&'static str, &'static str)> {
    let mut out: Vec<(&'static str, &'static str)> = vec![];
    for d in crate::analysis::model_download::DOWNLOADS.iter().chain(crate::analysis::model_download::SPEECH.iter()) {
        // Whisper's word lists come with the model.
        if d.title.starts_with("Whisper's") { continue; }
        // The model's name, without what it is for ("SAM 2.1 Tiny (chooses…)", "Whisper …: hearing").
        let name = d.title.split([':', '(']).next().unwrap_or(d.title).trim();
        let name = name.strip_suffix(" with DirectML").unwrap_or(name);
        if out.iter().any(|(t, _)| *t == name) { continue; }
        out.push((name, d.licence));
    }
    out
}

pub fn about_window(ctx: &egui::Context, open: &mut bool) {
    let mut close = false;
    let mut window_open = *open;
    egui::Window::new("About Destinova Studio").open(&mut window_open).collapsible(false).resizable(false).default_width(340.0)
        .show(ctx, |ui| {
            ui.set_min_width(440.0);
            widgets::dialog_heading(ui, "Version");
            widgets::dialog_row(ui, "Destinova Studio", |ui| { ui.label(format!("{} for Windows", env!("CARGO_PKG_VERSION"))); });
            widgets::dialog_hint(ui, &crate::update::about_text(&crate::update::updater()));
            widgets::dialog_heading(ui, "About");
            widgets::dialog_hint(ui, "A multi-track video editor. Projects open on the iPad and iPhone too.");
            widgets::dialog_row(ui, "Icons", |ui| { ui.label("Lucide (ISC licence)"); });
            widgets::dialog_heading(ui, "Credits for the optional downloads");
            for (name, licence) in model_credits() {
                widgets::dialog_row(ui, name, |ui| { ui.add(egui::Label::new(licence).wrap()); });
            }
            widgets::dialog_hint(ui, WESPEAKER_ATTRIBUTION);
            if widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel { close = true; }
        });
    *open = window_open && !close && !ctx.input(|i| i.key_pressed(egui::Key::Escape));
}

#[cfg(test)]
mod credit_tests {
    #[test]
    fn every_downloaded_model_is_credited_once() {
        let credits = super::model_credits();
        assert!(credits.iter().any(|(t, l)| t.contains("WeSpeaker") && l.contains("CC BY 4.0")));
        assert!(credits.iter().any(|(t, _)| t.starts_with("Whisper")) && !credits.iter().any(|(t, _)| t.starts_with("Whisper's")));
        assert!(credits.iter().any(|(t, _)| t.starts_with("SAM 2.1")) && credits.iter().any(|(t, _)| t.starts_with("BEN2")));
        assert_eq!(credits.iter().filter(|(t, _)| t.starts_with("ONNX Runtime")).count(), 1);
        assert!(super::WESPEAKER_ATTRIBUTION.contains("CC BY 4.0") && super::WESPEAKER_ATTRIBUTION.contains("VoxCeleb2"));
    }
}
