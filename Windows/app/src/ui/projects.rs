//! The first screen: every project, newest first, with New, Open, Rename and Delete.

use super::{theme, widgets, Go};
use crate::store::{self, ProjectSummary, Store};
use egui::{Align, Layout, RichText};
use std::path::PathBuf;
use std::time::SystemTime;

pub struct ProjectsScreen {
    projects: Vec<ProjectSummary>,
    /// The project being renamed and the name typed so far.
    renaming: Option<(PathBuf, String)>,
    /// The project waiting for "Delete" to be confirmed.
    deleting: Option<ProjectSummary>,
    error: Option<String>,
}

impl ProjectsScreen {
    pub fn new(store: &Store) -> ProjectsScreen {
        ProjectsScreen { projects: store.list(), renaming: None, deleting: None, error: None }
    }

    /// A placeholder while the screens change over.
    pub fn empty() -> ProjectsScreen { ProjectsScreen { projects: vec![], renaming: None, deleting: None, error: None } }

    pub fn show_error(&mut self, e: String) { self.error = Some(e); }

    fn reload(&mut self, store: &Store) { self.projects = store.list(); }

    pub fn ui(&mut self, ctx: &egui::Context, store: &Store) -> Go {
        let mut go = Go::Stay;
        egui::TopBottomPanel::top("projects-top")
            .frame(egui::Frame::new().fill(theme::PANEL).inner_margin(egui::Margin::symmetric(20, 12)))
            .show(ctx, |ui| {
                ui.with_layout(Layout::left_to_right(Align::Center), |ui| {
                    ui.set_min_height(theme::TOUCH);
                    ui.label(RichText::new("Destinova Studio").size(22.0).strong());
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        let new = ui.add(egui::Button::new(RichText::new("+  New project").color(egui::Color32::WHITE))
                            .fill(theme::ACCENT_DIM).min_size(egui::vec2(theme::TOUCH * 3.0, theme::TOUCH)));
                        new.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "New project"));
                        if new.clicked() {
                            match store.create(&next_name(&self.projects)) {
                                Ok((folder, _)) => go = Go::Open(folder),
                                Err(e) => self.error = Some(e),
                            }
                        }
                    });
                });
            });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin::symmetric(24, 16)))
            .show(ctx, |ui| {
                if let Some(e) = &self.error {
                    ui.colored_label(theme::DANGER, e);
                    ui.add_space(8.0);
                }
                ui.label(RichText::new("Projects").size(18.0).strong());
                ui.add_space(8.0);
                if self.projects.is_empty() {
                    ui.add_space(40.0);
                    ui.vertical_centered(|ui| {
                        ui.label(RichText::new("No projects yet").size(18.0));
                        ui.label(RichText::new("Make one with New project, then import your videos, sounds and pictures.").color(theme::TEXT_DIM));
                    });
                    return;
                }
                egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                    let now = SystemTime::now();
                    for p in self.projects.clone() {
                        if let Some(g) = self.row(ui, &p, now, store) { go = g; }
                    }
                });
            });
        self.confirm_delete(ctx, store);
        go
    }

    fn row(&mut self, ui: &mut egui::Ui, p: &ProjectSummary, now: SystemTime, store: &Store) -> Option<Go> {
        let mut go = None;
        let frame = egui::Frame::new().fill(theme::PANEL).corner_radius(8).inner_margin(egui::Margin::symmetric(14, 8));
        let inner = frame.show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(|ui| {
                ui.set_min_height(theme::TOUCH);
                let renaming_this = self.renaming.as_ref().is_some_and(|(f, _)| f == &p.folder);
                if renaming_this {
                    let (_, name) = self.renaming.as_mut().expect("checked");
                    let edit = ui.add(egui::TextEdit::singleline(name).desired_width(320.0).hint_text("Project name"));
                    edit.request_focus();
                    let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                    let escape = ui.input(|i| i.key_pressed(egui::Key::Escape));
                    if enter || widgets::tool_button(ui, "", "Save", "Save the new name", true).clicked() {
                        let (folder, name) = self.renaming.take().expect("checked");
                        if !name.trim().is_empty() {
                            if let Err(e) = store.rename(&folder, name.trim()) { self.error = Some(e); }
                        }
                        self.reload(store);
                    } else if escape || widgets::tool_button(ui, "", "Cancel", "Keep the old name", true).clicked() {
                        self.renaming = None;
                    }
                } else {
                    ui.vertical(|ui| {
                        ui.label(RichText::new(&p.name).size(15.0).strong());
                        let detail = match &p.problem {
                            Some(problem) => RichText::new(problem).color(theme::DANGER),
                            None => RichText::new(format!("Last changed: {}", store::describe_time(p.modified, now))).color(theme::TEXT_DIM),
                        };
                        ui.label(detail.size(12.0));
                    });
                }
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    if widgets::tool_button(ui, "🗑", "Delete", &format!("Delete {}", p.name), true).clicked() {
                        self.deleting = Some(p.clone());
                    }
                    if widgets::tool_button(ui, "✏", "Rename", &format!("Rename {}", p.name), p.problem.is_none()).clicked() {
                        self.renaming = Some((p.folder.clone(), p.name.clone()));
                    }
                    if widgets::tool_button(ui, "▶", "Open", &format!("Open {}", p.name), p.problem.is_none()).clicked() {
                        go = Some(Go::Open(p.folder.clone()));
                    }
                });
            });
        });
        let row = ui.interact(inner.response.rect, ui.id().with(&p.folder), egui::Sense::click());
        if row.double_clicked() && p.problem.is_none() { go = Some(Go::Open(p.folder.clone())); }
        ui.add_space(6.0);
        go
    }

    fn confirm_delete(&mut self, ctx: &egui::Context, store: &Store) {
        let Some(p) = self.deleting.clone() else { return };
        let modal = egui::Modal::new(egui::Id::new("confirm-delete")).show(ctx, |ui| {
            ui.set_width(380.0);
            ui.label(RichText::new(format!("Delete “{}”?", p.name)).size(17.0).strong());
            ui.add_space(4.0);
            ui.label("The project and the media copied into it are deleted. The original files stay where they are.");
            ui.add_space(12.0);
            ui.horizontal(|ui| {
                if widgets::tool_button(ui, "", "Cancel", "Keep the project", true).clicked() { self.deleting = None; }
                let delete = ui.add(egui::Button::new(RichText::new("Delete").color(egui::Color32::WHITE))
                    .fill(theme::DANGER).min_size(egui::vec2(theme::TOUCH * 2.0, theme::TOUCH)));
                if delete.clicked() {
                    if let Err(e) = store.delete(&p.folder) { self.error = Some(e); }
                    self.deleting = None;
                    self.reload(store);
                }
            });
        });
        if modal.should_close() { self.deleting = None; }
    }
}

/// "My project", then "My project 2", "My project 3"… whichever isn't taken.
fn next_name(projects: &[ProjectSummary]) -> String {
    let taken = |n: &str| projects.iter().any(|p| p.name == n);
    if !taken("My project") { return "My project".into(); }
    (2..).map(|i| format!("My project {i}")).find(|n| !taken(n)).expect("some number is free")
}
