//! The two small pieces the screens show: the status-bar item and the About text. Colours come from the current
//! egui style, which the app's theme sets, so they match the rest of the window.

use super::{UpdateState, Updater, VERSION};

/// One line for the status bar: nothing when there is nothing to say, otherwise the update's state with the
/// button that moves it on (Download → progress → Restart to update). Fits in a horizontal row.
pub fn update_banner(ui: &mut egui::Ui, updater: &mut Updater) {
    updater.set_context(ui.ctx());
    let asked = updater.was_asked();
    let visuals = ui.visuals().clone();
    match updater.state() {
        UpdateState::Idle => {}
        UpdateState::Checking => {
            if asked {
                ui.add(egui::Spinner::new().size(12.0));
                ui.label(egui::RichText::new("Checking for updates…").color(visuals.weak_text_color()));
            }
        }
        UpdateState::UpToDate => {
            if asked {
                ui.label(egui::RichText::new("Destinova Studio is up to date").color(visuals.weak_text_color()));
                close_button(ui, updater);
            }
        }
        UpdateState::Available { build, notes } => {
            let label = ui
                .label(egui::RichText::new(format!("Update available, build {build}")).color(visuals.hyperlink_color));
            if !notes.is_empty() {
                label.on_hover_text(format!("What's new:\n{notes}"));
            }
            let (text, tip) = if updater.installs_in_place() {
                ("Download", "Download the update; your work isn't interrupted")
            } else {
                ("Get it", "This folder can't be changed by the app, so the update's page opens in the browser")
            };
            if ui.small_button(text).on_hover_text(tip).clicked() {
                updater.download();
            }
        }
        UpdateState::Downloading { fraction } => {
            ui.label(egui::RichText::new("Downloading update…").color(visuals.weak_text_color()));
            ui.add(egui::ProgressBar::new(fraction).desired_width(90.0).desired_height(10.0).show_percentage());
        }
        UpdateState::Ready => {
            let text = match updater.new_build() {
                Some(b) => format!("Update available, build {b}, restart to update"),
                None => "Update ready, restart to update".to_string(),
            };
            ui.label(egui::RichText::new(text).color(visuals.hyperlink_color));
            if ui
                .small_button("Restart")
                .on_hover_text("Close Destinova Studio and open the new version")
                .clicked()
            {
                updater.restart_to_update();
            }
        }
        UpdateState::Failed(message) => {
            ui.label(egui::RichText::new("Update failed").color(visuals.error_fg_color)).on_hover_text(&message);
            if let Some(page) = updater.release_page() {
                if ui.small_button("Open page").on_hover_text("Download it by hand from GitHub").clicked() {
                    ui.ctx().open_url(egui::OpenUrl::new_tab(page));
                }
            }
            close_button(ui, updater);
        }
    }
}

fn close_button(ui: &mut egui::Ui, updater: &Updater) {
    if ui.small_button("×").on_hover_text("Hide this message").clicked() {
        updater.dismiss();
    }
}

// MARK: The Check for updates window and the notice

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

static WINDOW_OPEN: AtomicBool = AtomicBool::new(false);
/// The build whose notice was closed: it isn't shown again for that build.
static NOTICE_CLOSED_FOR: AtomicU64 = AtomicU64::new(0);

/// "Build 33", or "Dev build" for a copy built on someone's own computer: for the window's title, the start page
/// and the status bar.
pub fn build_label(build: super::Build) -> String {
    match build.number() { Some(n) => format!("Build {n}"), None => "Dev build".to_string() }
}

/// Help → Check for updates: opens the window and starts looking.
pub fn open_check_window() {
    WINDOW_OPEN.store(true, Ordering::Relaxed);
    super::updater().check_now();
}

/// The Check for updates window, when open: this build, then a spinner while it looks, and what it found, with the
/// button that moves on (Download → progress → Restart). Call every frame on every screen.
pub fn check_window(ctx: &egui::Context) {
    if !WINDOW_OPEN.load(Ordering::Relaxed) { return; }
    let updater = super::updater();
    updater.set_context(ctx);
    let mut open = true;
    let mut close = false;
    egui::Window::new("Check for updates").open(&mut open).collapsible(false).resizable(false)
        .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO).default_width(380.0).show(ctx, |ui| {
        ui.set_width(380.0);
        let visuals = ui.visuals().clone();
        let build = updater.current_build();
        match build.number() {
            Some(n) => { ui.label(egui::RichText::new(format!("You have build {n}")).strong()); }
            None => {
                ui.label(egui::RichText::new("You have a dev build").strong());
                ui.label("This copy was built on this computer, not by GitHub, so it doesn't update itself. \
                          Install a build from the repository's Releases page to get updates.");
            }
        }
        ui.label(egui::RichText::new(format!("Version {VERSION}")).color(visuals.weak_text_color()));
        ui.add_space(8.0);
        if build.number().is_some() {
            match updater.state() {
                UpdateState::Idle => {
                    if ui.button("Check now").clicked() { updater.check_now(); }
                }
                UpdateState::Checking => {
                    ui.horizontal(|ui| { ui.spinner(); ui.label("Looking for a new build on GitHub…"); });
                }
                UpdateState::UpToDate => {
                    ui.label(egui::RichText::new("You're up to date.").color(visuals.hyperlink_color));
                }
                UpdateState::Available { build: new, notes } => {
                    ui.label(egui::RichText::new(format!("Build {new} is available.")).strong().color(visuals.hyperlink_color));
                    if !notes.is_empty() {
                        egui::ScrollArea::vertical().max_height(140.0).show(ui, |ui| { ui.label(notes); });
                    }
                    ui.add_space(4.0);
                    if updater.installs_in_place() {
                        if ui.button("Download").on_hover_text("Your work isn't interrupted; restart when it's ready").clicked() {
                            updater.download();
                        }
                    } else if let Some(page) = updater.release_page() {
                        ui.label("This folder can't be changed by the app: download the new build from its page.");
                        if ui.button("Open the download page").clicked() { ui.ctx().open_url(egui::OpenUrl::new_tab(page)); }
                    }
                }
                UpdateState::Downloading { fraction } => {
                    ui.label("Downloading the new build…");
                    ui.add(egui::ProgressBar::new(fraction).show_percentage());
                }
                UpdateState::Ready => {
                    let text = match updater.new_build() {
                        Some(b) => format!("Build {b} is downloaded."),
                        None => "The update is downloaded.".to_string(),
                    };
                    ui.label(egui::RichText::new(text).strong().color(visuals.hyperlink_color));
                    ui.label("Restarting closes Destinova Studio (your project is saved) and opens the new build.");
                    if ui.button("Restart now").clicked() { updater.restart_to_update(); }
                }
                UpdateState::Failed(message) => {
                    ui.label(egui::RichText::new("Couldn't check for updates.").color(visuals.error_fg_color));
                    ui.label(message);
                    ui.horizontal(|ui| {
                        if ui.button("Try again").clicked() { updater.check_now(); }
                        if let Some(page) = updater.release_page() {
                            if ui.button("Open the download page").clicked() { ui.ctx().open_url(egui::OpenUrl::new_tab(page)); }
                        }
                    });
                }
            }
        }
        ui.add_space(8.0);
        let row = egui::vec2(ui.available_width(), ui.spacing().interact_size.y);
        ui.allocate_ui_with_layout(row, egui::Layout::right_to_left(egui::Align::Center), |ui| {
            if ui.button("Close").clicked() { close = true; }
        });
    });
    if !open || close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) {
        WINDOW_OPEN.store(false, Ordering::Relaxed);
        updater.dismiss();
    }
}

/// A notice in the window's top right corner when a check the app made by itself found a new build (or one is
/// downloaded): what it is, and Download or Restart. Closing it hides it for that build. Call every frame.
pub fn update_notice(ctx: &egui::Context) {
    if WINDOW_OPEN.load(Ordering::Relaxed) { return; }
    let updater = super::updater();
    updater.set_context(ctx);
    let state = updater.state();
    let Some(new) = updater.new_build() else { return };
    if !matches!(state, UpdateState::Available { .. } | UpdateState::Downloading { .. } | UpdateState::Ready) { return; }
    if NOTICE_CLOSED_FOR.load(Ordering::Relaxed) == new { return; }
    egui::Area::new(egui::Id::new("update-notice")).order(egui::Order::Foreground)
        .anchor(egui::Align2::RIGHT_TOP, egui::vec2(-12.0, 34.0)).show(ctx, |ui| {
        egui::Frame::popup(ui.style()).inner_margin(egui::Margin::symmetric(12, 8)).show(ui, |ui| {
            ui.horizontal(|ui| {
                let visuals = ui.visuals().clone();
                let text = match state {
                    UpdateState::Ready => format!("Build {new} is ready"),
                    UpdateState::Downloading { .. } => format!("Downloading build {new}…"),
                    _ => format!("Build {new} is available"),
                };
                ui.label(egui::RichText::new(text).strong().color(visuals.hyperlink_color));
                match state {
                    UpdateState::Downloading { fraction } => { ui.add(egui::ProgressBar::new(fraction).desired_width(90.0)); }
                    UpdateState::Ready => { if ui.button("Restart").clicked() { updater.restart_to_update(); } }
                    _ => {
                        if updater.installs_in_place() {
                            if ui.button("Download").clicked() { updater.download(); }
                        } else if ui.button("Details").clicked() {
                            WINDOW_OPEN.store(true, Ordering::Relaxed);
                        }
                    }
                }
                if ui.small_button("×").on_hover_text("Hide until the next build").clicked() {
                    NOTICE_CLOSED_FOR.store(new, Ordering::Relaxed);
                }
            });
        });
    });
}

/// The text for Help → About: the version, the build number and where updates stand.
pub fn about_text(updater: &Updater) -> String {
    let build = updater.current_build();
    let mut s = format!("Destinova Studio for Windows\nVersion {VERSION}, build {build}\n\n");
    let status = match (build.number(), updater.state()) {
        (None, _) => "This copy was built on this computer, so it doesn't update itself.".to_string(),
        (Some(_), UpdateState::Checking) => "Checking for updates…".to_string(),
        (Some(_), UpdateState::Available { build, .. }) => format!("Build {build} is available."),
        (Some(_), UpdateState::Downloading { fraction }) => {
            format!("Downloading the update ({:.0} %).", fraction * 100.0)
        }
        (Some(_), UpdateState::Ready) => match updater.new_build() {
            Some(b) => format!("Build {b} is downloaded: restart to update."),
            None => "An update is downloaded: restart to update.".to_string(),
        },
        (Some(_), UpdateState::Failed(m)) => format!("The last update attempt failed: {m}"),
        (Some(_), UpdateState::UpToDate | UpdateState::Idle) => {
            "Updates come from GitHub; the app checks once a day, or use Help → Check for updates.".to_string()
        }
    };
    s.push_str(&status);
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn about_says_the_build() {
        let u = Updater::with(super::super::Build::Dev, None, false);
        let text = about_text(&u);
        assert!(text.contains(&format!("Version {VERSION}, build dev")), "{text}");
        assert!(text.contains("doesn't update itself"));
    }

    #[test]
    fn banner_draws_in_every_state() {
        let mut u = Updater::with(super::super::Build::Number(3), None, false);
        let ctx = egui::Context::default();
        let states = [
            UpdateState::Idle,
            UpdateState::Checking,
            UpdateState::UpToDate,
            UpdateState::Available { build: 4, notes: "x".into() },
            UpdateState::Downloading { fraction: 0.5 },
            UpdateState::Ready,
            UpdateState::Failed("no".into()),
        ];
        for state in states {
            u.inner.lock().state = state;
            let _ = ctx.run(Default::default(), |ctx| {
                egui::CentralPanel::default().show(ctx, |ui| ui.horizontal(|ui| update_banner(ui, &mut u)));
            });
            assert!(!about_text(&u).is_empty());
        }
    }
}
