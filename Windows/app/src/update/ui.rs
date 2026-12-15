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
