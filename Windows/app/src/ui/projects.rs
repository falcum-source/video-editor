//! The first screen: every project, newest first, with New, Open, Rename and Delete.

use super::{icons, theme, widgets, Go};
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
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin { left: 12, right: 12, top: 6, bottom: 4 }))
            .show_separator_line(false)
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.set_min_height(theme::TOUCH);
                    super::editor_screen::app_tile(ui);
                    ui.vertical(|ui| {
                        ui.spacing_mut().item_spacing.y = 0.0;
                        ui.add_space(2.0);
                        ui.label(RichText::new("Destinova Studio").font(theme::bold(17.0)).color(egui::Color32::WHITE));
                        ui.label(RichText::new("Projects").size(13.0).color(theme::TEXT_DIM));
                    });
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        if widgets::accent_button(ui, &format!("{}  New project", icons::PLUS), "New project", true).clicked() {
                            match store.create(&next_name(&self.projects)) {
                                Ok((folder, _)) => go = Go::Open(folder),
                                Err(e) => self.error = Some(e),
                            }
                        }
                    });
                });
            });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin { left: 6, right: 6, top: 3, bottom: 6 }))
            .show(ctx, |ui| {
                // A card in the middle, no wider than reads comfortably.
                let full = ui.available_rect_before_wrap();
                let width = full.width().min(980.0);
                let rect = egui::Rect::from_min_size(egui::pos2(full.center().x - width / 2.0, full.min.y), egui::vec2(width, full.height()));
                let mut card = ui.new_child(egui::UiBuilder::new().max_rect(rect));
                widgets::panel_frame(egui::Margin::ZERO).inner_margin(egui::Margin { left: 12, right: 12, top: 0, bottom: 10 }).show(&mut card, |ui| {
                    ui.set_min_size(ui.available_size());
                    widgets::panel_header(ui, &[("", "Projects")], 0, |ui| {
                        let n = self.projects.len();
                        ui.label(RichText::new(format!("{n} project{}", if n == 1 { "" } else { "s" })).color(theme::TEXT_DIM).size(13.0));
                    });
                    if let Some(e) = &self.error {
                        ui.add_space(6.0);
                        ui.colored_label(theme::DANGER, format!("{}  {e}", icons::ALERT));
                    }
                    ui.add_space(8.0);
                    if self.projects.is_empty() {
                        ui.add_space(40.0);
                        ui.vertical_centered(|ui| {
                            ui.label(RichText::new(icons::FILM).size(36.0).color(theme::ACCENT));
                            ui.add_space(6.0);
                            ui.label(RichText::new("No projects yet").font(theme::bold(18.0)));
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
            });
        self.confirm_delete(ctx, store);
        go
    }

    fn row(&mut self, ui: &mut egui::Ui, p: &ProjectSummary, now: SystemTime, store: &Store) -> Option<Go> {
        let mut go = None;
        let inner = widgets::card().inner_margin(egui::Margin::symmetric(12, 8)).show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(|ui| {
                ui.set_min_height(theme::TOUCH);
                let (tile, _) = ui.allocate_exact_size(egui::vec2(40.0, 40.0), egui::Sense::hover());
                ui.painter().rect_filled(tile, 8, theme::ACCENT_DIM);
                ui.painter().text(tile.center(), egui::Align2::CENTER_CENTER, icons::FILM, egui::FontId::proportional(18.0), theme::ACCENT);
                let renaming_this = self.renaming.as_ref().is_some_and(|(f, _)| f == &p.folder);
                if renaming_this {
                    let (_, name) = self.renaming.as_mut().expect("checked");
                    let edit = ui.add(egui::TextEdit::singleline(name).desired_width((ui.available_width() - 260.0).clamp(120.0, 320.0)).hint_text("Project name"));
                    edit.widget_info(|| egui::WidgetInfo::text_edit(true, name.clone(), "", "New name for the project"));
                    edit.request_focus();
                    let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                    let escape = ui.input(|i| i.key_pressed(egui::Key::Escape));
                    if enter || widgets::plain_button(ui, &format!("{}  Save", icons::CHECK), "Save the new name", true).clicked() {
                        let (folder, name) = self.renaming.take().expect("checked");
                        if !name.trim().is_empty() {
                            if let Err(e) = store.rename(&folder, name.trim()) { self.error = Some(e); }
                        }
                        self.reload(store);
                    } else if escape || widgets::plain_button(ui, "Cancel", "Keep the old name", true).clicked() {
                        self.renaming = None;
                    }
                } else {
                    ui.vertical(|ui| {
                        ui.spacing_mut().item_spacing.y = 2.0;
                        ui.add(egui::Label::new(RichText::new(&p.name).font(theme::bold(15.0)).color(egui::Color32::WHITE)).truncate());
                        let detail = match &p.problem {
                            Some(problem) => RichText::new(problem).color(theme::DANGER),
                            None => RichText::new(format!("Last changed: {}", store::describe_time(p.modified, now))).color(theme::TEXT_DIM),
                        };
                        ui.add(egui::Label::new(detail.size(12.0)).truncate());
                    });
                }
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    if widgets::sized_icon_button(ui, icons::TRASH, &format!("Delete {}", p.name), true, theme::TOUCH, 17.0).clicked() {
                        self.deleting = Some(p.clone());
                    }
                    if widgets::sized_icon_button(ui, icons::PENCIL, &format!("Rename {}", p.name), p.problem.is_none(), theme::TOUCH, 17.0).clicked() {
                        self.renaming = Some((p.folder.clone(), p.name.clone()));
                    }
                    let open = widgets::flat_tool(ui, icons::FOLDER, "Open", &format!("Open {}", p.name), p.problem.is_none(), true, Some(theme::ACCENT));
                    if open.clicked() { go = Some(Go::Open(p.folder.clone())); }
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
            ui.label(RichText::new(format!("Delete “{}”?", p.name)).font(theme::bold(17.0)).color(egui::Color32::WHITE));
            ui.add_space(4.0);
            ui.label("The project and the media copied into it are deleted. The original files stay where they are.");
            ui.add_space(12.0);
            ui.horizontal(|ui| {
                if widgets::plain_button(ui, "Cancel", "Keep the project", true).clicked() { self.deleting = None; }
                let delete = ui.add(egui::Button::new(RichText::new(format!("{}  Delete", icons::TRASH)).color(egui::Color32::WHITE))
                    .fill(theme::DANGER).corner_radius(8).min_size(egui::vec2(theme::TOUCH * 2.0, theme::TOUCH)));
                delete.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Delete the project"));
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
