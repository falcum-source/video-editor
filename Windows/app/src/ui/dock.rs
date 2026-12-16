//! The docking workspace, as in Premiere: every panel is a tab that can be dragged to any side of another, stacked
//! with others, split off or floated in a window of its own (egui_dock does the dragging). A workspace is one
//! arrangement; four come with the app (Editing, Color, Audio, Effects) and more can be saved. As in Premiere, each
//! workspace remembers the changes made to it ("live") apart from how it was saved, so "Reset to saved layout"
//! brings the saved one back. All of it is kept in `%APPDATA%\Destinova Studio\workspaces.json`; a missing or
//! damaged file just means the usual workspaces.
//!
//! A panel can also go into a real window of its own (right-click its tab), which can be moved to another screen;
//! closing that window puts the panel back in the dock.
//!
//! The panels' own drawing stays where it was (editor_screen.rs draws each tab); this file only arranges them.

use super::theme;
use egui_dock::{DockState, NodeIndex, Style};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Every panel the editor has.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Panel {
    Project,
    Effects,
    Markers,
    History,
    Source,
    Program,
    Timeline,
    EffectControls,
    Color,
    Mixer,
    Scopes,
    Captions,
    Proxies,
    Transcript,
    Templates,
    Library,
}

impl Panel {
    pub fn title(self) -> &'static str {
        match self {
            Panel::Project => "Project",
            Panel::Effects => "Effects",
            Panel::Markers => "Markers",
            Panel::History => "History",
            Panel::Source => "Source",
            Panel::Program => "Program",
            Panel::Timeline => "Timeline",
            Panel::EffectControls => "Effect Controls",
            Panel::Color => "Color",
            Panel::Mixer => "Audio Track Mixer",
            Panel::Scopes => "Scopes",
            Panel::Captions => "Captions",
            Panel::Proxies => "Proxies",
            Panel::Transcript => "Transcript",
            Panel::Templates => "Templates",
            Panel::Library => "Library",
        }
    }
}

/// The workspaces that come with the app, in the Window → Workspaces menu's order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuiltIn { Editing, Color, Audio, Effects }

impl BuiltIn {
    pub const ALL: [BuiltIn; 4] = [BuiltIn::Editing, BuiltIn::Color, BuiltIn::Audio, BuiltIn::Effects];

    pub fn name(self) -> &'static str {
        match self { BuiltIn::Editing => "Editing", BuiltIn::Color => "Color", BuiltIn::Audio => "Audio", BuiltIn::Effects => "Effects" }
    }

    /// The arrangement it starts with. Fractions are the share the first (old) part of each split keeps.
    pub fn layout(self) -> DockState<Panel> {
        use Panel::*;
        let mut d = DockState::new(vec![Program]);
        let s = d.main_surface_mut();
        match self {
            // The editor as it always was: the media at the left (Project and Library above, Effects, Templates and
            // History below), the monitors in the middle, Effect Controls and its neighbours at the right (the
            // sound and words ones below), the timeline the whole width along the bottom.
            BuiltIn::Editing => {
                let [top, _] = s.split_below(NodeIndex::root(), 0.6, vec![Timeline]);
                let [monitors, left] = s.split_left(top, 0.17, vec![Project, Library, Markers]);
                s.split_below(left, 0.55, vec![Effects, Templates, History]);
                let [program, right] = s.split_right(monitors, 0.75, vec![EffectControls, Color, Mixer]);
                s.split_below(right, 0.62, vec![Captions, Transcript, Proxies]);
                // As Premiere: the Source monitor left of the Program monitor.
                s.split_left(program, 0.5, vec![Source]);
            }
            // As Premiere's Color workspace: the scopes beside a big program monitor, the Color panel the whole
            // height at the right.
            BuiltIn::Color => {
                let [main, _] = s.split_right(NodeIndex::root(), 0.76, vec![Color, EffectControls]);
                let [top, _] = s.split_below(main, 0.64, vec![Timeline]);
                s.split_left(top, 0.36, vec![Scopes, Project]);
            }
            // As Premiere's Audio workspace: the mixer the whole height at the left, beside the program monitor and
            // the timeline (tall faders, every strip in view), Effect Controls (with its sound cards) at the right.
            BuiltIn::Audio => {
                let [right, _] = s.split_left(NodeIndex::root(), 0.36, vec![Mixer, Project]);
                let [top, _] = s.split_below(right, 0.5, vec![Timeline]);
                s.split_right(top, 0.6, vec![EffectControls, Captions, Transcript]);
            }
            // Effect Controls next to the monitor, the Effects browser at the right.
            BuiltIn::Effects => {
                let [top, _] = s.split_below(NodeIndex::root(), 0.6, vec![Timeline]);
                let [program, _] = s.split_left(top, 0.3, vec![EffectControls]);
                s.split_right(program, 0.7, vec![Effects, Project]);
            }
        }
        d
    }
}

/// One workspace: how it was saved, and how it is now.
#[derive(Clone, Serialize, Deserialize)]
pub struct Workspace {
    pub name: String,
    pub saved: DockState<Panel>,
    pub live: DockState<Panel>,
    /// Panels in windows of their own (real Windows windows, which can go on another screen).
    #[serde(default)]
    pub windows: Vec<Panel>,
    /// Where each panel's own window was last (left, top, width, height, in points), to open it there again.
    #[serde(default)]
    pub window_rects: std::collections::BTreeMap<Panel, [f32; 4]>,
}

impl Workspace {
    fn new(name: &str, layout: DockState<Panel>) -> Workspace {
        Workspace { name: name.to_string(), saved: layout.clone(), live: layout, windows: vec![], window_rects: Default::default() }
    }
}

/// Every workspace and which is in use.
#[derive(Clone, Serialize, Deserialize)]
pub struct Workspaces {
    pub list: Vec<Workspace>,
    pub current: usize,
    /// Which version of the built-in arrangements the file has: older ones are brought up to date when read.
    #[serde(default)]
    pub layouts: u32,
}

/// The built-in arrangements' version, raised whenever one of them changes (2: the left and right stacks split).
const LAYOUTS: u32 = 2;

impl Default for Workspaces {
    fn default() -> Self {
        Workspaces { list: BuiltIn::ALL.iter().map(|b| Workspace::new(b.name(), b.layout())).collect(), current: 0, layouts: LAYOUTS }
    }
}

impl Workspaces {
    pub fn live(&self) -> &DockState<Panel> { &self.list[self.current].live }
    pub fn live_mut(&mut self) -> &mut DockState<Panel> { &mut self.list[self.current].live }
    pub fn name(&self) -> &str { &self.list[self.current].name }
    pub fn names(&self) -> Vec<String> { self.list.iter().map(|w| w.name.clone()).collect() }

    /// Switches to a workspace by its place in the list (nothing for one that isn't there).
    pub fn switch(&mut self, index: usize) {
        if index < self.list.len() { self.current = index; }
    }

    pub fn switch_to(&mut self, b: BuiltIn) {
        if let Some(i) = self.list.iter().position(|w| w.name == b.name()) { self.current = i; }
    }

    /// Window → Workspaces → Reset to saved layout.
    pub fn reset(&mut self) {
        let w = &mut self.list[self.current];
        w.live = w.saved.clone();
        w.windows.clear();
    }

    /// Save as new workspace: the arrangement now, under a new name (an existing name is replaced). Gives false for
    /// an empty name.
    pub fn save_as(&mut self, name: &str) -> bool {
        let name = name.trim();
        if name.is_empty() { return false; }
        let layout = self.live().clone();
        match self.list.iter().position(|w| w.name.eq_ignore_ascii_case(name)) {
            Some(i) => { self.list[i] = Workspace::new(name, layout); self.current = i; }
            None => { self.list.push(Workspace::new(name, layout)); self.current = self.list.len() - 1; }
        }
        true
    }

    /// Whether a panel shows (as a tab anywhere, floating windows included).
    pub fn shows(&self, p: Panel) -> bool { self.live().find_tab(&p).is_some() || self.windows().contains(&p) }

    /// The panels in windows of their own.
    pub fn windows(&self) -> &[Panel] { &self.list[self.current].windows }

    /// Moves a panel out of the dock into a window of its own.
    pub fn pop_out(&mut self, p: Panel) {
        self.hide(p);
        self.list[self.current].windows.push(p);
    }

    /// Where a panel's own window was last, if it had one.
    pub fn window_rect(&self, p: Panel) -> Option<egui::Rect> {
        self.list[self.current].window_rects.get(&p).map(|r| egui::Rect::from_min_size(egui::pos2(r[0], r[1]), egui::vec2(r[2], r[3])))
    }

    pub fn set_window_rect(&mut self, p: Panel, r: egui::Rect) {
        self.list[self.current].window_rects.insert(p, [r.min.x.round(), r.min.y.round(), r.width().round(), r.height().round()]);
    }

    /// The dock's own floating windows (inside the main window) left against the main window's edge (`area`, the
    /// dock's room): their panels go into windows of their own, where they were. Gives how many moved out.
    pub fn float_out_at_edges(&mut self, ctx: &egui::Context, area: egui::Rect, origin: egui::Pos2) -> usize {
        let edge = 6.0;
        let live = self.live_mut();
        let mut out: Vec<(Vec<Panel>, egui::Rect)> = vec![];
        let windows: Vec<egui_dock::SurfaceIndex> = live.iter_surfaces().enumerate()
            .filter(|(_, s)| matches!(s, egui_dock::Surface::Window(..))).map(|(i, _)| egui_dock::SurfaceIndex(i)).collect();
        for s in windows {
            // egui_dock draws each floating window as the egui window "window <surface>" (its own WindowState
            // doesn't keep where).
            let Some(rect) = ctx.memory(|m| m.area_rect(egui::Id::new(format!("window {s:?}")))) else { continue };
            if !rect.is_finite() || rect.width() < 1.0 { continue; }
            if !touches_edge(rect, area, edge) { continue; }
            let tabs: Vec<Panel> = live[s].tabs().copied().collect();
            if let Some(egui_dock::Surface::Window(..)) = live.remove_surface(s) { out.push((tabs, rect)); }
        }
        let n = out.len();
        for (tabs, rect) in out {
            for (k, p) in tabs.into_iter().enumerate() {
                let r = rect.translate(origin.to_vec2() + egui::vec2(24.0, 24.0) * k as f32);
                self.set_window_rect(p, r);
                self.list[self.current].windows.push(p);
            }
        }
        n
    }

    /// Its window was closed: the panel goes back into the dock where it belongs.
    pub fn dock_back(&mut self, p: Panel) {
        self.list[self.current].windows.retain(|w| *w != p);
        self.focus(p);
    }

    /// Shows a panel and brings its tab to the front: where it already is, else beside the panels it shares a
    /// place with in the saved arrangement (as Premiere puts a panel back where it belongs), else in a floating
    /// window.
    pub fn focus(&mut self, p: Panel) {
        if self.windows().contains(&p) { return; }
        if !self.shows(p) {
            let neighbours: Vec<Panel> = self.list[self.current].saved.iter_all_tabs()
                .find(|(_, t)| **t == p)
                .and_then(|((s, n), _)| self.list[self.current].saved[s][n].tabs().map(|t| t.to_vec()))
                .unwrap_or_default();
            let live = self.live_mut();
            let home = neighbours.iter().find_map(|n| live.find_tab(n));
            match home {
                Some((s, n, _)) => {
                    if let Some(leaf) = live[s][n].get_leaf_mut() { leaf.append_tab(p); }
                }
                None => { live.add_window(vec![p]); }
            }
        }
        let live = self.live_mut();
        if let Some((s, n, t)) = live.find_tab(&p) {
            live.set_active_tab((s, n, t));
            live.set_focused_node_and_surface((s, n));
        }
    }

    /// Takes a panel away (Window menu, Shift+number).
    pub fn hide(&mut self, p: Panel) {
        self.list[self.current].windows.retain(|w| *w != p);
        let live = self.live_mut();
        if let Some((s, n, t)) = live.find_tab(&p) { live.remove_tab((s, n, t)); }
    }

    /// Window menu and Shift+number: a panel that shows in front is taken away; one hidden or behind another tab
    /// comes to the front.
    pub fn toggle(&mut self, p: Panel) {
        if self.in_front(p) { self.hide(p) } else { self.focus(p) }
    }

    /// Whether a panel shows and is the chosen tab of its place.
    pub fn in_front(&self, p: Panel) -> bool {
        if self.windows().contains(&p) { return true; }
        let live = self.live();
        live.find_tab(&p).is_some_and(|(s, n, t)| live[s][n].get_leaf().is_some_and(|l| l.active == t))
    }

    fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("workspaces.json")) }

    pub fn load() -> Option<Workspaces> {
        let text = std::fs::read_to_string(Workspaces::file()?).ok()?;
        Workspaces::from_json(&text)
    }

    fn from_json(text: &str) -> Option<Workspaces> {
        let mut w: Workspaces = serde_json::from_str(text).ok()?;
        if w.list.is_empty() { return None; }
        w.current = w.current.min(w.list.len() - 1);
        // The built-in workspaces' arrangements changed since the file was written: theirs replace the old ones (the
        // workspaces saved under new names are kept as they are).
        if w.layouts < LAYOUTS {
            for b in BuiltIn::ALL {
                if let Some(x) = w.list.iter_mut().find(|x| x.name == b.name()) { *x = Workspace::new(b.name(), b.layout()); }
            }
            w.layouts = LAYOUTS;
        }
        // Workspaces added to the app since the file was written.
        for b in BuiltIn::ALL {
            if !w.list.iter().any(|x| x.name == b.name()) { w.list.push(Workspace::new(b.name(), b.layout())); }
        }
        Some(w)
    }

    /// The file's text. The places the dock last drew each part are left out: they are worked out again from the
    /// splits' fractions every frame, and before the first one they are "nothing" (infinite), which JSON can't hold.
    pub fn to_json(&self) -> String {
        let mut w = self.clone();
        for d in w.list.iter_mut().flat_map(|w| [&mut w.saved, &mut w.live]) {
            for (_, node) in d.iter_all_nodes_mut() {
                node.set_rect(egui::Rect::ZERO);
                if let Some(leaf) = node.get_leaf_mut() { leaf.viewport = egui::Rect::ZERO; }
            }
        }
        serde_json::to_string(&w).unwrap_or_default()
    }

    /// Writes the file; a failure only means the workspaces aren't remembered, so it is not reported.
    pub fn save(&self) {
        let Some(file) = Workspaces::file() else { return };
        if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
        let _ = std::fs::write(file, self.to_json());
    }
}

/// Whether a floating window is (within `edge` points) against the side of the room it floats in.
fn touches_edge(rect: egui::Rect, area: egui::Rect, edge: f32) -> bool {
    rect.min.x <= area.min.x + edge || rect.min.y <= area.min.y + edge || rect.max.x >= area.max.x - edge || rect.max.y >= area.max.y - edge
}

/// egui_dock's look, from the theme's colours and sizes (so a restyle of theme.rs reaches the tabs and splitters).
pub fn style(egui_style: &egui::Style) -> Style {
    let mut s = Style::from_egui(egui_style);
    // The panels float as rounded cards on the window's background, with a gap between them (the splitters).
    s.dock_area_padding = Some(egui::Margin { left: 4, right: 4, top: 2, bottom: 2 });
    s.main_surface_border_stroke = egui::Stroke::NONE;
    s.main_surface_border_rounding = egui::CornerRadius::ZERO;

    s.separator.width = 4.0;
    s.separator.extra_interact_width = 2.0;
    s.separator.extra = 120.0;
    s.separator.color_idle = *theme::BG;
    s.separator.color_hovered = *theme::ACCENT_DIM;
    s.separator.color_dragged = theme::ACCENT_MID;

    // The tab strip: the top of the card, a shade lighter than its body, with the card's rounded top corners.
    let r = theme::PANEL_RADIUS;
    s.tab_bar.bg_fill = *theme::SURFACE;
    s.tab_bar.height = theme::TAB_HEIGHT;
    s.tab_bar.hline_color = *theme::LINE;
    s.tab_bar.corner_radius = egui::CornerRadius { nw: *r, ne: *r, sw: 0, se: 0 };
    s.tab_bar.fill_tab_bar = false;
    // Tabs that don't fit scroll with the wheel; no bar under them (it read as a stray line).
    s.tab_bar.show_scroll_bar_on_overflow = false;
    s.tab_bar.inner_margin = egui::Margin { left: 2, right: 4, top: 0, bottom: 0 };

    // A short strip, as Premiere's: the chosen tab is the body's colour with white words (no box round it), the
    // others grey words on the strip, a soft shade on hover.
    let tab = |bg, text, outline| egui_dock::TabInteractionStyle {
        bg_fill: bg, text_color: text, outline_color: outline, corner_radius: egui::CornerRadius::ZERO,
    };
    s.tab.active = tab(*theme::PANEL, egui::Color32::WHITE, egui::Color32::TRANSPARENT);
    s.tab.inactive = tab(*theme::SURFACE, *theme::TEXT_DIM, egui::Color32::TRANSPARENT);
    s.tab.hovered = tab(*theme::RAISED, *theme::TEXT, egui::Color32::TRANSPARENT);
    // The panel the person works in, as Premiere marks it: its tab's name in the accent colour.
    s.tab.focused = tab(*theme::PANEL, theme::ACCENT, egui::Color32::TRANSPARENT);
    s.tab.active_with_kb_focus = s.tab.active.clone();
    s.tab.inactive_with_kb_focus = s.tab.inactive.clone();
    s.tab.focused_with_kb_focus = s.tab.focused.clone();
    s.tab.hline_below_active_tab_name = false;
    s.tab.spacing = 2.0;
    s.tab.tab_body.bg_fill = *theme::PANEL;
    s.tab.tab_body.stroke = egui::Stroke::new(1.0_f32, theme::LINE);
    s.tab.tab_body.corner_radius = egui::CornerRadius { nw: 0, ne: 0, sw: *r, se: *r };
    // The panels' own drawing keeps PANEL_PAD at its sides (and reaches over it for strips that run edge to edge).
    s.tab.tab_body.inner_margin = egui::Margin { left: theme::PANEL_PAD, right: theme::PANEL_PAD, top: 0, bottom: 2 };

    // The tabs' × stays faint until the pointer is on it, so a row of tabs stays calm.
    s.buttons.close_tab_color = theme::TEXT_FAINT.gamma_multiply(0.7);
    s.buttons.close_tab_active_color = egui::Color32::WHITE;
    s.buttons.close_tab_bg_fill = *theme::HOVER;

    s.overlay.selection_color = theme::ACCENT.gamma_multiply(0.35);
    s.overlay.button_color = *theme::ACCENT_DIM;
    s.overlay.button_border_stroke = egui::Stroke::new(1.0_f32, theme::ACCENT);
    s.overlay.hovered_leaf_highlight.color = theme::ACCENT.gamma_multiply(0.12);
    s.overlay.hovered_leaf_highlight.stroke = egui::Stroke::new(1.0_f32, theme::ACCENT);
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_built_in_workspace_shows_the_monitor_and_timeline() {
        for b in BuiltIn::ALL {
            let d = b.layout();
            assert!(d.find_tab(&Panel::Program).is_some(), "{}", b.name());
            assert!(d.find_tab(&Panel::Timeline).is_some(), "{}", b.name());
            let tabs: Vec<Panel> = d.iter_all_tabs().map(|(_, t)| *t).collect();
            let unique: std::collections::HashSet<Panel> = tabs.iter().copied().collect();
            assert_eq!(tabs.len(), unique.len(), "a panel shows twice in {}", b.name());
        }
        let editing = BuiltIn::Editing.layout();
        for p in [Panel::Project, Panel::Effects, Panel::Markers, Panel::History, Panel::Source, Panel::EffectControls, Panel::Color, Panel::Mixer, Panel::Captions, Panel::Proxies, Panel::Transcript, Panel::Templates, Panel::Library] {
            assert!(editing.find_tab(&p).is_some(), "{p:?}");
        }
        assert!(BuiltIn::Color.layout().find_tab(&Panel::Scopes).is_some());
    }

    /// A panel closed with its tab's × (the dock takes the tab out) comes back from the Window menu beside its
    /// neighbours, and Reset layout brings every closed panel back.
    #[test]
    fn a_closed_panel_comes_back_from_the_window_menu_and_reset() {
        let mut w = Workspaces::default();
        for p in [Panel::Captions, Panel::Project] {
            let at = w.live().find_tab(&p).unwrap();
            w.live_mut().remove_tab(at);
            assert!(!w.shows(p));
        }
        w.toggle(Panel::Captions);
        assert!(w.in_front(Panel::Captions));
        let (s, n, _) = w.live().find_tab(&Panel::Captions).unwrap();
        assert_eq!(w.live().find_tab(&Panel::Transcript).map(|x| (x.0, x.1)), Some((s, n)), "back beside its neighbours");
        w.reset();
        assert!(w.shows(Panel::Project) && w.shows(Panel::Captions));
    }

    #[test]
    fn panels_hide_and_come_back_where_they_were() {
        let mut w = Workspaces::default();
        assert!(w.shows(Panel::Mixer) && !w.in_front(Panel::Mixer));
        // Behind Effect Controls: Shift+6 brings it to the front, again takes it away.
        w.toggle(Panel::Mixer);
        assert!(w.in_front(Panel::Mixer));
        w.toggle(Panel::Mixer);
        assert!(!w.shows(Panel::Mixer));
        // Back beside Effect Controls, its neighbours in the saved layout.
        w.focus(Panel::Mixer);
        let (s, n, _) = w.live().find_tab(&Panel::Mixer).unwrap();
        assert_eq!(w.live().find_tab(&Panel::EffectControls).map(|x| (x.0, x.1)), Some((s, n)));
        // Scopes isn't in Editing: it floats.
        w.focus(Panel::Scopes);
        assert!(w.in_front(Panel::Scopes));
        assert_eq!(w.live().surfaces_count(), 2);
        // Out into a window of its own and back.
        w.pop_out(Panel::Timeline);
        assert!(w.shows(Panel::Timeline) && w.in_front(Panel::Timeline) && w.live().find_tab(&Panel::Timeline).is_none());
        w.dock_back(Panel::Timeline);
        assert!(w.windows().is_empty() && w.live().find_tab(&Panel::Timeline).is_some());
        w.pop_out(Panel::Mixer);
        w.reset();
        assert!(w.windows().is_empty());
    }

    #[test]
    fn workspaces_switch_reset_save_and_read_back() {
        let mut w = Workspaces::default();
        w.hide(Panel::Project);
        w.switch_to(BuiltIn::Color);
        assert_eq!(w.name(), "Color");
        assert!(w.shows(Panel::Scopes));
        // Editing kept its change; Reset brings the saved one back.
        w.switch_to(BuiltIn::Editing);
        assert!(!w.shows(Panel::Project));
        w.reset();
        assert!(w.shows(Panel::Project));
        w.hide(Panel::Effects);
        assert!(w.save_as("  My edit "));
        assert!(!w.save_as("   "));
        assert_eq!(w.name(), "My edit");
        assert_eq!(w.list.len(), 5);
        let back = Workspaces::from_json(&w.to_json()).unwrap();
        assert_eq!(back.name(), "My edit");
        assert!(!back.shows(Panel::Effects) && back.shows(Panel::Project));
        assert_eq!(back.names(), w.names());
        // A damaged file, or one without the built-ins, still gives every workspace.
        assert!(Workspaces::from_json("{oops").is_none());
        let only_mine = serde_json::to_string(&Workspaces { list: vec![back.list[4].clone()], current: 3, layouts: LAYOUTS }).unwrap();
        let w = Workspaces::from_json(&only_mine).unwrap();
        assert_eq!((w.current, w.list.len()), (0, 5));
    }

    #[test]
    fn editing_keeps_its_stacks_short_and_old_files_get_the_new_arrangement() {
        let d = BuiltIn::Editing.layout();
        let leaf_of = |p: Panel| d.find_tab(&p).map(|(s, n, _)| (s, n)).unwrap();
        // Project and Effects, Effect Controls and Captions are in different places now.
        assert_ne!(leaf_of(Panel::Project), leaf_of(Panel::Effects));
        assert_ne!(leaf_of(Panel::EffectControls), leaf_of(Panel::Captions));
        for (_, leaf) in d.iter_leaves() { assert!(leaf.tabs.len() <= 3, "{:?}", leaf.tabs); }
        // A file from before (no version): the built-ins are brought up to date, a saved one of the person's kept.
        let mut old = Workspaces::default();
        old.list[0].saved = DockState::new(vec![Panel::Program, Panel::Project, Panel::Effects]);
        old.list[0].live = old.list[0].saved.clone();
        old.save_as("Mine");
        let mut json: serde_json::Value = serde_json::from_str(&old.to_json()).unwrap();
        json.as_object_mut().unwrap().remove("layouts");
        let back = Workspaces::from_json(&json.to_string()).unwrap();
        assert_eq!(back.layouts, LAYOUTS);
        assert_ne!(back.list[0].live.find_tab(&Panel::Project).map(|x| x.1), back.list[0].live.find_tab(&Panel::Effects).map(|x| x.1));
        let mine = back.list.iter().find(|w| w.name == "Mine").unwrap();
        assert_eq!(mine.live.find_tab(&Panel::Project).map(|x| x.1), mine.live.find_tab(&Panel::Effects).map(|x| x.1));
    }

    struct Blank;
    impl egui_dock::TabViewer for Blank {
        type Tab = Panel;
        fn title(&mut self, t: &mut Panel) -> egui::WidgetText { t.title().into() }
        fn ui(&mut self, _: &mut egui::Ui, _: &mut Panel) {}
    }

    /// Draws the live arrangement for a few frames in a 1000×700 window; gives the dock's room.
    fn draw(w: &mut Workspaces, ctx: &egui::Context) -> egui::Rect {
        let mut room = egui::Rect::NOTHING;
        for _ in 0..3 {
            let input = egui::RawInput { screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1000.0, 700.0))), ..Default::default() };
            let _ = ctx.run(input, |ctx| {
                egui::CentralPanel::default().show(ctx, |ui| {
                    room = ui.max_rect();
                    egui_dock::DockArea::new(w.live_mut()).show_inside(ui, &mut Blank);
                });
            });
        }
        room
    }

    #[test]
    fn a_floating_panel_left_at_the_edge_gets_a_window_of_its_own() {
        let room = egui::Rect::from_min_max(egui::pos2(8.0, 8.0), egui::pos2(992.0, 692.0));
        let at = |x: f32, y: f32| egui::Rect::from_min_size(egui::pos2(x, y), egui::vec2(300.0, 150.0));
        assert!(!touches_edge(at(300.0, 200.0), room, 6.0));
        assert!(touches_edge(at(692.0, 200.0), room, 6.0));
        assert!(touches_edge(at(10.0, 200.0), room, 6.0));
        assert!(touches_edge(at(300.0, 540.0), room, 6.0));
        // A floating panel in the middle stays where it is (inside the dock).
        let mut w = Workspaces::default();
        w.hide(Panel::Mixer);
        let middle = w.live_mut().add_window(vec![Panel::Mixer]);
        w.live_mut().get_window_state_mut(middle).unwrap().set_position(egui::pos2(300.0, 200.0)).set_size(egui::vec2(200.0, 150.0));
        let ctx = egui::Context::default();
        let drawn = draw(&mut w, &ctx);
        assert_eq!(w.float_out_at_edges(&ctx, drawn, egui::pos2(100.0, 50.0)), 0);
        assert!(w.live().find_tab(&Panel::Mixer).is_some() && w.windows().is_empty());
        // One in a window of its own is remembered with where it was.
        w.pop_out(Panel::Scopes);
        w.set_window_rect(Panel::Scopes, egui::Rect::from_min_size(egui::pos2(1950.0, 120.0), egui::vec2(800.0, 450.0)));
        let back = Workspaces::from_json(&w.to_json()).unwrap();
        assert_eq!(back.window_rect(Panel::Scopes), w.window_rect(Panel::Scopes));
        assert_eq!(back.windows(), &[Panel::Scopes]);
    }
}
