//! Window → Show program on second display: the program monitor's picture, full screen and nothing else, on a
//! display chosen from this PC's (as Premiere's Mercury Transmit to a second monitor, for a client or a TV). It
//! shows what the Program monitor shows; Esc (or the same command again) closes it. With one display it covers
//! that one, so it works everywhere.

use super::theme;
use egui::{Color32, Pos2, Rect, RichText, Vec2};

/// One display: its name and where it is on the desktop, in physical pixels.
#[derive(Clone, Debug, PartialEq)]
pub struct Display {
    pub name: String,
    pub rect: [i32; 4],
    pub primary: bool,
}

/// This PC's displays, the main one first. Off Windows (and if Windows says nothing): one, the main display.
pub fn displays() -> Vec<Display> {
    #[cfg(windows)]
    {
        let found = windows_displays();
        if !found.is_empty() { return found; }
    }
    vec![Display { name: "Main display".into(), rect: [0, 0, 1920, 1080], primary: true }]
}

#[cfg(windows)]
fn windows_displays() -> Vec<Display> {
    use windows::Win32::Foundation::{LPARAM, RECT};
    use windows::Win32::Graphics::Gdi::{EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO, MONITORINFOEXW};
    unsafe extern "system" fn each(monitor: HMONITOR, _: HDC, _: *mut RECT, data: LPARAM) -> windows::core::BOOL {
        let list = unsafe { &mut *(data.0 as *mut Vec<Display>) };
        let mut info = MONITORINFOEXW::default();
        info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
        if unsafe { GetMonitorInfoW(monitor, &mut info as *mut MONITORINFOEXW as *mut MONITORINFO) }.as_bool() {
            let r = info.monitorInfo.rcMonitor;
            let end = info.szDevice.iter().position(|&c| c == 0).unwrap_or(info.szDevice.len());
            let device = String::from_utf16_lossy(&info.szDevice[..end]).trim_start_matches(r"\\.\").to_string();
            list.push(Display { name: device, rect: [r.left, r.top, r.right, r.bottom], primary: info.monitorInfo.dwFlags & 1 != 0 });
        }
        true.into()
    }
    let mut list: Vec<Display> = vec![];
    unsafe { let _ = EnumDisplayMonitors(None, None, Some(each), LPARAM(&mut list as *mut Vec<Display> as isize)); }
    list.sort_by_key(|d| !d.primary);
    list
}

/// What a display is called in the menu: "Display 2 (DISPLAY2), 2560 × 1440", "main" for the main one.
pub fn display_title(i: usize, d: &Display) -> String {
    let (w, h) = (d.rect[2] - d.rect[0], d.rect[3] - d.rect[1]);
    let main = if d.primary { ", main" } else { "" };
    format!("Display {} ({}), {w} × {h}{main}", i + 1, d.name)
}

/// The display to offer first: another one than the main, if there is one.
pub fn preferred(list: &[Display]) -> usize { list.iter().position(|d| !d.primary).unwrap_or(0) }

#[derive(Default)]
pub struct ProgramOutput {
    /// The display it shows on, while it shows.
    pub showing: Option<Display>,
    /// Choosing the display (more than one): the list and the one picked.
    choosing: Option<(Vec<Display>, usize)>,
}

impl ProgramOutput {
    pub fn is_showing(&self) -> bool { self.showing.is_some() }

    /// The menu command: shows it (asking which display when there are several), or closes it.
    pub fn toggle(&mut self) {
        if self.showing.take().is_some() { return; }
        let list = displays();
        if list.len() <= 1 { self.showing = list.into_iter().next(); } else { let i = preferred(&list); self.choosing = Some((list, i)); }
    }

    /// The display chooser, while it is open.
    pub fn chooser(&mut self, ctx: &egui::Context) {
        let Some((list, picked)) = &mut self.choosing else { return };
        let (mut go, mut close) = (false, false);
        let modal = egui::Modal::new(egui::Id::new("program-output-chooser")).show(ctx, |ui| {
            ui.set_width(360.0);
            ui.label(RichText::new("Show program on").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
            ui.add_space(6.0);
            for (i, d) in list.iter().enumerate() { ui.radio_value(picked, i, display_title(i, d)); }
            ui.add_space(6.0);
            ui.label(RichText::new("The picture fills that display. Press Esc there (or choose this command again) to close it.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if super::widgets::accent_button(ui, "Show", "Show the program full screen on that display", true).clicked() { go = true; }
                    if super::widgets::plain_button(ui, "Cancel", "Don't show it", true).clicked() { close = true; }
                });
            });
        });
        if go { self.showing = list.get(*picked).cloned(); }
        if go || close || modal.should_close() { self.choosing = None; }
    }

    /// The full-screen window, drawing `picture(painter, rect)` (the program's picture fitted in `rect`). Gives
    /// false when it was closed (Esc, or the window closed).
    pub fn show(&mut self, ctx: &egui::Context, mut picture: impl FnMut(&egui::Painter, Rect)) {
        let Some(display) = self.showing.clone() else { return };
        // Window positions are in points of the main window's scale; full screen then takes the display it is on.
        let ppp = ctx.pixels_per_point().max(0.1);
        let pos = Pos2::new(display.rect[0] as f32 / ppp + 20.0, display.rect[1] as f32 / ppp + 20.0);
        let builder = egui::ViewportBuilder::default().with_title("Program – Destinova Studio").with_position(pos)
            .with_inner_size(Vec2::new(640.0, 360.0)).with_fullscreen(true).with_decorations(false);
        let mut close = false;
        ctx.show_viewport_immediate(egui::ViewportId::from_hash_of("program-output"), builder, |vctx, _| {
            close = vctx.input(|i| i.viewport().close_requested() || i.key_pressed(egui::Key::Escape));
            egui::CentralPanel::default().frame(egui::Frame::new().fill(Color32::BLACK)).show(vctx, |ui| {
                let screen = ui.max_rect();
                picture(ui.painter(), screen);
                vctx.request_repaint_after(std::time::Duration::from_millis(16));
            });
        });
        if close { self.showing = None; }
    }
}

/// `size` fitted inside `room` (as large as it goes, centred, its shape kept).
pub fn fit(size: Vec2, room: Rect) -> Rect {
    let aspect = size.x.max(1.0) / size.y.max(1.0);
    let mut s = Vec2::new(room.width(), room.width() / aspect);
    if s.y > room.height() { s = Vec2::new(room.height() * aspect, room.height()); }
    Rect::from_center_size(room.center(), s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_picture_fills_the_display_keeping_its_shape() {
        let screen = Rect::from_min_size(Pos2::ZERO, Vec2::new(1920.0, 1200.0));
        let r = fit(Vec2::new(1920.0, 1080.0), screen);
        assert_eq!((r.width(), r.height()), (1920.0, 1080.0));
        assert_eq!(r.min.y, 60.0);
        let tall = fit(Vec2::new(1080.0, 1920.0), screen);
        assert_eq!(tall.height(), 1200.0);
    }

    #[test]
    fn another_display_is_offered_first_and_one_display_still_works() {
        let main = Display { name: "DISPLAY1".into(), rect: [0, 0, 2560, 1440], primary: true };
        let tv = Display { name: "DISPLAY2".into(), rect: [2560, 0, 4480, 1080], primary: false };
        assert_eq!(preferred(&[main.clone(), tv.clone()]), 1);
        assert_eq!(preferred(std::slice::from_ref(&main)), 0);
        assert_eq!(display_title(1, &tv), "Display 2 (DISPLAY2), 1920 × 1080");
        assert_eq!(display_title(0, &main), "Display 1 (DISPLAY1), 2560 × 1440, main");
        assert!(!displays().is_empty());
    }
}
