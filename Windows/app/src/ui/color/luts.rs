//! Creative looks (LUTs): the selected clip's look with its intensity (which can be animated with keyframes), and
//! the look browser: the built-in looks, each shown on the same sample landscape, and `.cube` files imported into
//! the project. As on the iPad, an imported file is copied into the project's folder, `<project>/LUTs/<id>.cube`,
//! and listed in `LUTs/index.json`, so the project keeps its looks when it moves (the iPad reads the same files).

use super::model::{self, BuiltInLook, ColorAdjustment, LutReference};
use super::{commit, dragging, hint, icons, percent, theme};
use crate::editor::looks;
use crate::editor::{Editor, Waker};
use crate::render::lut::CubeLut;
use crossbeam_channel::Receiver;
use editor_core::{Clip, Easing, Id};
use egui::{Color32, Pos2, Rect, RichText};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// An imported `.cube` file, as the iPad lists it in `LUTs/index.json` (LUTLibrary.Imported).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Imported {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default)]
    pub size: usize,
    #[serde(default = "yes", rename = "is3D")]
    pub is_3d: bool,
}

fn yes() -> bool { true }

impl Imported {
    pub fn reference(&self) -> LutReference {
        LutReference::new(&self.id, &self.name, 1.0)
    }
}

/// `<project>/LUTs`.
pub fn folder(project_folder: &Path) -> PathBuf { project_folder.join("LUTs") }
fn index_file(folder: &Path) -> PathBuf { folder.join("index.json") }
fn file(folder: &Path, id: &str) -> PathBuf { folder.join(format!("{id}.cube")) }

/// The looks imported into a project, in the order they came in. Files without an entry in the index (put there by
/// hand) are listed by their file name, as on the iPad.
pub fn list(folder: &Path) -> Vec<Imported> {
    let mut items: Vec<Imported> = std::fs::read(index_file(folder)).ok()
        .and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
    let mut present: Vec<String> = std::fs::read_dir(folder).map(|d| d.filter_map(|e| {
        let name = e.ok()?.file_name().to_string_lossy().into_owned();
        let id = name.strip_suffix(".cube")?;
        uuid_like(id).then(|| id.to_string())
    }).collect()).unwrap_or_default();
    items.retain(|i| present.iter().any(|p| p.eq_ignore_ascii_case(&i.id)));
    present.sort();
    for id in present {
        if !items.iter().any(|i| i.id.eq_ignore_ascii_case(&id)) {
            items.push(Imported { id, name: "Look".into(), title: None, size: 0, is_3d: true });
        }
    }
    items
}

fn uuid_like(s: &str) -> bool {
    s.len() == 36 && s.chars().enumerate().all(|(i, c)| if [8, 13, 18, 23].contains(&i) { c == '-' } else { c.is_ascii_hexdigit() })
}

/// What a `.cube` file is: its title, 3D or 1D, its size. The same checks as Swift's `CubeLUT.parse`, so a file
/// the iPad refuses is refused here too, with the same words.
pub fn read_cube(text: &str) -> Result<(Option<String>, bool, usize), String> {
    let mut title = None;
    let mut size: Option<(bool, usize)> = None;
    let (mut domain_min, mut domain_max) = ([0f64; 3], [1f64; 3]);
    let (mut expected, mut count, mut data_started) = (0usize, 0usize, false);
    // Lines end in \n, \r\n or \r, as Swift splits them.
    for (n, raw) in text.replace("\r\n", "\n").split(['\n', '\r']).enumerate() {
        let line_no = n + 1;
        let line = if n == 0 { raw.trim_start_matches('\u{feff}') } else { raw };
        let trimmed = line.trim_start_matches([' ', '\t']);
        if let Some(rest) = trimmed.strip_prefix("TITLE") {
            if data_started { return Err(format!("Line {line_no}: TITLE comes after the table's numbers.")); }
            let name = rest.trim();
            let name = name.strip_prefix('"').and_then(|n| n.find('"').map(|end| &n[..end])).unwrap_or(name);
            title = Some(name.to_string());
            continue;
        }
        let line = line.split('#').next().unwrap_or("");
        let parts: Vec<&str> = line.split([' ', '\t']).filter(|s| !s.is_empty()).collect();
        let Some(first) = parts.first() else { continue };
        if first.starts_with(|c: char| c.is_alphabetic()) {
            if data_started { return Err(format!("Line {line_no}: {first} comes after the table's numbers.")); }
            let numbers = |want: usize| -> Result<Vec<f64>, String> {
                if parts.len() != want + 1 { return Err(format!("Line {line_no}: {first} needs {want} number{}.", if want == 1 { "" } else { "s" })); }
                parts[1..].iter().map(|s| s.parse::<f64>().ok().filter(|v| v.is_finite())
                    .ok_or_else(|| format!("Line {line_no}: \"{s}\" after {first} isn't a number."))).collect()
            };
            match *first {
                "LUT_1D_SIZE" | "LUT_3D_SIZE" => {
                    let three = *first == "LUT_3D_SIZE";
                    let n: usize = parts.get(1).filter(|_| parts.len() == 2).and_then(|s| s.parse().ok())
                        .ok_or_else(|| format!("Line {line_no}: {first} needs one whole number."))?;
                    if size.is_some() { return Err(format!("Line {line_no}: The table's size is given twice.")); }
                    let limit = if three { 65 } else { 65_536 };
                    if !(2..=limit).contains(&n) { return Err(format!("Line {line_no}: {first} {n} isn't supported (2 to {limit}).")); }
                    expected = if three { n * n * n } else { n };
                    size = Some((three, n));
                }
                "DOMAIN_MIN" => { let v = numbers(3)?; domain_min = [v[0], v[1], v[2]]; }
                "DOMAIN_MAX" => { let v = numbers(3)?; domain_max = [v[0], v[1], v[2]]; }
                "LUT_1D_INPUT_RANGE" | "LUT_3D_INPUT_RANGE" => { let v = numbers(2)?; domain_min = [v[0]; 3]; domain_max = [v[1]; 3]; }
                _ => {}
            }
            continue;
        }
        if expected == 0 { return Err(format!("Line {line_no}: Numbers come before LUT_3D_SIZE or LUT_1D_SIZE.")); }
        data_started = true;
        if parts.len() != 3 { return Err(format!("Line {line_no}: Each line of the table needs 3 numbers (red, green, blue).")); }
        if count >= expected { return Err(format!("Line {line_no}: The table has more than the {expected} lines its size says.")); }
        for s in &parts {
            if !s.parse::<f32>().is_ok_and(|v| v.is_finite()) { return Err(format!("Line {line_no}: \"{s}\" isn't a number.")); }
        }
        count += 1;
    }
    let Some((three, n)) = size else { return Err("This isn't a .cube file: it has no LUT_3D_SIZE or LUT_1D_SIZE.".into()) };
    if count != expected { return Err(format!("The table has {count} lines; its size needs {expected}.")); }
    if (0..3).any(|c| domain_min[c] >= domain_max[c]) { return Err("DOMAIN_MIN must be below DOMAIN_MAX in every channel.".into()); }
    Ok((title.filter(|t| !t.is_empty()), three, n))
}

/// Reads a `.cube` file and copies it into the project's looks folder under a new id. Slow for big files: called
/// on a thread of its own.
pub fn import(from: &Path, folder: &Path) -> Result<Imported, String> {
    let size = std::fs::metadata(from).map(|m| m.len()).unwrap_or(0);
    // A 65³ table written with long numbers is about 12 MB.
    if size >= 64 << 20 { return Err("That file is too large for a .cube look.".into()); }
    let data = std::fs::read(from).map_err(|_| "That file couldn't be read.".to_string())?;
    let text = String::from_utf8_lossy(&data);
    let (title, is_3d, n) = read_cube(&text)?;
    let id = Id::new().to_string();
    std::fs::create_dir_all(folder).map_err(|e| crate::store::friendly("Couldn't make the project's looks folder", &e))?;
    let target = file(folder, &id);
    std::fs::write(&target, &data).map_err(|e| crate::store::friendly("Couldn't copy the look into the project", &e))?;
    let stem = from.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let name = title.clone().unwrap_or(stem);
    let item = Imported { id, name: if name.is_empty() { "Look".into() } else { name }, title, size: n, is_3d };
    let mut index = list(folder);
    index.retain(|i| i.id != item.id);
    index.push(item.clone());
    if let Err(e) = write_index(folder, &index) {
        let _ = std::fs::remove_file(&target);
        return Err(e);
    }
    Ok(item)
}

/// Imports every `.cube` file directly in `dir`, in name order. Gives what came in and the names left out (unreadable
/// or not a look).
pub fn import_folder(dir: &Path, target: &Path) -> (Vec<Imported>, Vec<String>) {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir).map(|d| d.filter_map(|e| e.ok().map(|e| e.path())).collect()).unwrap_or_default();
    files.retain(|f| f.is_file() && f.extension().is_some_and(|e| e.eq_ignore_ascii_case("cube")));
    files.sort();
    let (mut added, mut skipped) = (vec![], vec![]);
    for f in files {
        match import(&f, target) {
            Ok(item) => added.push(item),
            Err(_) => skipped.push(f.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()),
        }
    }
    (added, skipped)
}

/// Removes an imported look from the project (the caller checks first that no clip uses it).
pub fn remove(folder: &Path, id: &str) -> Result<(), String> {
    let _ = std::fs::remove_file(file(folder, id));
    let index: Vec<Imported> = list(folder).into_iter().filter(|i| i.id != id).collect();
    write_index(folder, &index)
}

fn write_index(folder: &Path, items: &[Imported]) -> Result<(), String> {
    let text = serde_json::to_vec(items).map_err(|e| e.to_string())?;
    let temp = folder.join("index.json.writing");
    std::fs::write(&temp, text).and_then(|_| std::fs::rename(&temp, index_file(folder)))
        .map_err(|e| crate::store::friendly("Couldn't write the project's list of looks", &e))
}

// MARK: On screen

#[derive(Default)]
pub struct LutBrowser {
    open: bool,
    /// The project's imported looks, read when the browser opens (not on every redraw).
    imported: Vec<Imported>,
    /// An import going on: its result comes back from a thread.
    importing: Option<Receiver<Option<Result<Imported, String>>>>,
    /// A whole folder being imported: what came in, and how many files were left out.
    importing_folder: Option<Receiver<Option<(Vec<Imported>, Vec<String>)>>>,
    /// The imported looks' tables, to show each on the sample landscape (None: unreadable).
    tables: HashMap<String, Option<Arc<CubeLut>>>,
    problem: Option<String>,
}

impl LutBrowser {
    pub fn close(&mut self) { self.open = false; }
    /// For the build's screenshot (DESTINOVA_DEMO_SCENE "dlg-luts").
    pub fn open_for_demo(&mut self) { self.open = true; }

    /// The selected clip's look: its name (click to browse), remove, its intensity with keyframes.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, color: &ColorAdjustment) {
        ui.horizontal(|ui| {
            let name = color.lut.as_ref().map_or("None".to_string(), |l| if l.name.is_empty() { "Look".into() } else { l.name.clone() });
            let r = ui.add(egui::Button::new(format!("{}  {name}", icons::APERTURE)).min_size(egui::vec2(ui.available_width() - 40.0, 28.0)));
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Browse looks, now {name}")));
            if r.on_hover_text("Browse looks (LUTs)").clicked() { self.show(editor); }
            let remove = ui.add_enabled(color.lut.is_some(), egui::Button::new(icons::CLOSE).frame_when_inactive(false).min_size(egui::vec2(28.0, 28.0)));
            remove.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, color.lut.is_some(), "Remove look"));
            if remove.on_hover_text("Remove look").clicked() {
                let next = ColorAdjustment { lut: None, ..color.clone() };
                commit(editor, clip.id, "Remove look", &next);
            }
        });
        if let Some(lut) = &color.lut {
            if lut.built_in_look().is_none() && !self.file_there(editor, &lut.id) {
                ui.label(RichText::new("The file for this look is missing. Import the .cube file again.").color(theme::AMBER).size(12.0));
            }
            intensity(ui, editor, clip, lut);
        }
    }

    fn file_there(&self, editor: &Editor, id: &str) -> bool {
        let dir = folder(&editor.folder);
        [id.to_string(), id.to_uppercase(), id.to_lowercase()].iter().any(|i| file(&dir, i).is_file())
    }

    fn show(&mut self, editor: &mut Editor) {
        editor.pause();
        self.imported = list(&folder(&editor.folder));
        self.problem = None;
        self.open = true;
    }

    /// The browser window, while it is open.
    pub fn window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(rx) = &self.importing {
            if let Ok(result) = rx.try_recv() {
                self.importing = None;
                match result {
                    Some(Ok(item)) => {
                        self.imported = list(&folder(&editor.folder));
                        self.apply(editor, Some(item.reference()));
                    }
                    Some(Err(e)) => self.problem = Some(e),
                    None => {}
                }
            }
        }
        if let Some(rx) = &self.importing_folder {
            if let Ok(result) = rx.try_recv() {
                self.importing_folder = None;
                if let Some((added, skipped)) = result {
                    self.imported = list(&folder(&editor.folder));
                    self.problem = Some(match (added.len(), skipped.len()) {
                        (0, 0) => "There are no .cube files in that folder.".to_string(),
                        (n, 0) => format!("Imported {n} look{}.", if n == 1 { "" } else { "s" }),
                        (n, m) => format!("Imported {n}, left out {m}: {}", skipped.join(", ")),
                    });
                }
            }
        }
        if !self.open { return; }
        let (mut open, mut close) = (true, false);
        let current = editor.selected_clip().and_then(|c| ColorAdjustment::of(c).lut);
        egui::Window::new("Looks (LUTs)").id(egui::Id::new("lut-browser")).open(&mut open).collapsible(false).resizable(true)
            .default_size([460.0, 520.0]).show(ctx, |ui| {
                ui.set_min_width(460.0);
                let busy = self.importing.is_some() || self.importing_folder.is_some();
                if busy { ui.horizontal(|ui| { ui.spinner(); ui.label("Importing look…"); }); }
                if let Some(p) = &self.problem { ui.label(RichText::new(p).color(theme::DANGER)); }
                super::super::widgets::dialog_heading(ui, "Selected clip");
                super::super::widgets::dialog_row(ui, "Look", |ui| {
                    let none = ui.add_enabled(!busy, egui::Button::new(format!("{}  None", if current.is_none() { icons::CHECK } else { " " })));
                    if none.clicked() { self.apply(editor, None); }
                });
                super::super::widgets::dialog_hint(ui, "Click a look to use it on the selected clip; the intensity and its animation are kept.");
                egui::ScrollArea::vertical().auto_shrink([false, false]).max_height(380.0).show(ui, |ui| {
                    super::super::widgets::dialog_heading(ui, "Built-in looks");
                    let width = ui.available_width();
                    let columns = ((width / 140.0).floor() as usize).clamp(1, 4);
                    let tile_width = (width - 8.0 * (columns as f32 - 1.0)) / columns as f32;
                    egui::Grid::new("builtin-looks").spacing([8.0, 8.0]).show(ui, |ui| {
                        for (i, look) in BuiltInLook::ALL.iter().enumerate() {
                            let chosen = current.as_ref().is_some_and(|c| c.built_in_look() == Some(*look));
                            if look_tile(ui, *look, chosen, tile_width).clicked() { self.apply(editor, Some(LutReference::built_in(*look))); }
                            if (i + 1) % columns == 0 { ui.end_row(); }
                        }
                    });
                    super::super::widgets::dialog_heading(ui, "Project looks");
                    if self.imported.is_empty() { hint(ui, "Import a .cube file to use it on clips in this project."); }
                    let items = self.imported.clone();
                    egui::Grid::new("project-looks").spacing([8.0, 8.0]).show(ui, |ui| {
                        for (i, item) in items.iter().enumerate() {
                            let chosen = current.as_ref().is_some_and(|c| c.id.eq_ignore_ascii_case(&item.id));
                            let table = self.table(editor, &item.id);
                            let r = tile(ui, &item.name, |c| match &table {
                                Some(t) => t.apply([c[0] as f32, c[1] as f32, c[2] as f32]).map(f64::from),
                                None => c,
                            }, chosen, tile_width);
                            let detail = if item.size > 0 { if item.is_3d { format!("3D · {}³", item.size) } else { format!("1D · {}", item.size) } } else { String::new() };
                            if r.clone().on_hover_text(format!("{} {detail}\nClick to use it on the selected clip; right-click to delete it from this project", item.name)).clicked() {
                                self.apply(editor, Some(item.reference()));
                            }
                            r.context_menu(|ui| {
                                if ui.button(format!("{}  Delete from this project", icons::TRASH)).clicked() { self.delete(editor, item); ui.close(); }
                            });
                            if (i + 1) % columns == 0 { ui.end_row(); }
                        }
                    });
                });
                let buttons = super::super::widgets::dialog_buttons(ui, |ui| {
                    ui.add_enabled_ui(!busy, |ui| {
                        if ui.button(format!("{}  Import .cube…", icons::DOWNLOAD)).clicked() { self.pick(ctx, editor); }
                        if ui.button(format!("{}  Import folder…", icons::FOLDER)).on_hover_text("Import every .cube file in a folder").clicked() { self.pick_folder(ctx, editor); }
                    });
                }, "Close", None);
                if buttons.cancel { close = true; }
            });
        if !open || close { self.open = false; }
    }

    /// Gives the selected clip a look, keeping the intensity and its animation it had (auditioning looks keeps
    /// the animation on the shot, as on the iPad).
    fn apply(&mut self, editor: &mut Editor, look: Option<LutReference>) {
        let Some(clip) = editor.selected_clip().cloned() else {
            self.problem = Some("Select the clip to change its look.".into());
            return;
        };
        let mut color = ColorAdjustment::of(&clip);
        let mut look = look;
        if let (Some(new), Some(old)) = (look.as_mut(), color.lut.as_ref()) {
            new.intensity = old.intensity;
            new.intensity_keyframes = old.intensity_keyframes.clone();
        }
        let name = if look.is_none() { "Remove look" } else { "Look" };
        color.lut = look;
        if !editor.edit(name, |p| model::set_color(p, clip.id, &color)) {
            self.problem = Some("Couldn't change the look. Check that the track is unlocked.".into());
            return;
        }
        self.problem = None;
        if editor.playhead() < clip.start || editor.playhead() >= clip.end() { editor.seek(clip.start); }
    }

    /// An imported look's table, read once (None when the file can't be read).
    fn table(&mut self, editor: &Editor, id: &str) -> Option<Arc<CubeLut>> {
        let dir = folder(&editor.folder);
        self.tables.entry(id.to_string()).or_insert_with(|| {
            let text = std::fs::read_to_string(file(&dir, id)).ok()?;
            CubeLut::parse(&text).ok().map(Arc::new)
        }).clone()
    }

    /// Windows' folder dialog on a thread of its own, then every .cube file in the folder is imported there.
    fn pick_folder(&mut self, ctx: &egui::Context, editor: &Editor) {
        if self.importing.is_some() || self.importing_folder.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        let target = folder(&editor.folder);
        std::thread::spawn(move || {
            let result = rfd::FileDialog::new().set_title("Import the looks in a folder").pick_folder().map(|dir| import_folder(&dir, &target));
            let _ = tx.send(result);
            waker();
        });
        self.importing_folder = Some(rx);
    }

    fn delete(&mut self, editor: &mut Editor, item: &Imported) {
        let users = model::clips_using_lut(editor.project(), &item.id);
        if users > 0 {
            self.problem = Some(if users == 1 { "A clip still uses this look. Remove it from that clip first.".into() }
                                else { format!("{users} clips still use this look. Remove it from them first.") });
            return;
        }
        match remove(&folder(&editor.folder), &item.id) {
            Ok(()) => { self.imported = list(&folder(&editor.folder)); self.problem = None; }
            Err(e) => self.problem = Some(e),
        }
    }

    /// Windows' open dialog on a thread of its own, then the import on that thread too.
    fn pick(&mut self, ctx: &egui::Context, editor: &Editor) {
        if self.importing.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        let target = folder(&editor.folder);
        std::thread::spawn(move || {
            let picked = rfd::FileDialog::new().set_title("Import a look").add_filter("Cube LUT", &["cube", "CUBE"]).pick_file();
            let result = picked.map(|from| {
                if !from.extension().is_some_and(|e| e.eq_ignore_ascii_case("cube")) { return Err("Choose a .cube file.".to_string()); }
                import(&from, &target)
            });
            let _ = tx.send(result);
            waker();
        });
        self.importing = Some(rx);
    }
}

/// The look's intensity at the playhead, with its keyframe buttons: previous, add or remove here, next, and stop
/// animating.
fn intensity(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, lut: &LutReference) {
    let project = editor.project();
    let time = project.settings.frame_rate.snap(editor.playhead());
    let inside = time >= clip.start && time <= clip.end();
    let animated = !lut.intensity_keyframes.is_empty();
    let value = lut.intensity_at(clip.source_time(time.max(clip.start).min(clip.end())));
    let n = looks::neighbours(project, clip, &lut.intensity_keyframes, time);
    let id = clip.id;
    let mut v = value;
    ui.horizontal(|ui| {
        ui.label("Intensity");
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let small = |ui: &mut egui::Ui, icon: &str, label: &str, enabled: bool, colour: Color32| {
                let b = ui.add_enabled(enabled, egui::Button::new(RichText::new(icon).size(13.0).color(colour)).frame_when_inactive(false).min_size(egui::vec2(22.0, 22.0)));
                b.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, label));
                b.on_hover_text(label).clicked()
            };
            if small(ui, icons::RIGHT, "Next keyframe", n.next.is_some(), *theme::TEXT) { if let Some(t) = n.next { editor.seek(t); } }
            let here = n.current.is_some();
            let label = if here { "Remove the keyframe here" } else if animated { "Add a keyframe here" } else { "Animate the intensity (a keyframe here)" };
            if diamond_button(ui, here, label, inside) {
                editor.pause();
                let t = editor.playhead();
                if here {
                    editor.edit("Remove keyframe", |p| model::remove_lut_keyframe(p, id, t));
                } else if !animated {
                    editor.edit("Animate look", |p| model::set_lut_keyframing(p, id, true, t));
                } else {
                    editor.edit("Look intensity", |p| model::set_lut_intensity(p, id, value, Some(t)));
                }
            }
            if small(ui, icons::LEFT, "Previous keyframe", n.previous.is_some(), *theme::TEXT) { if let Some(t) = n.previous { editor.seek(t); } }
            ui.label(RichText::new(percent(value)).monospace().color(theme::ACCENT));
        });
    });
    let bar = super::super::widgets::slider(ui, inside || !animated, &mut v, 0.0..=1.0);
    bar.widget_info(|| egui::WidgetInfo::slider(true, v, "Look intensity"));
    dragging(editor, &bar, "Look intensity", |editor| {
        if bar.changed() {
            let t = editor.playhead();
            let change = |p: &mut editor_core::Project| model::set_lut_intensity(p, id, v, Some(t));
            if editor.is_dragging() { let _ = editor.drag_update(change); } else { editor.edit("Look intensity", change); }
        }
    });
    if animated {
        ui.horizontal(|ui| {
            if let Some(k) = n.current {
                let mut easing = k.easing;
                let names = [(Easing::Linear, "Linear"), (Easing::EaseInOut, "Ease in and out"), (Easing::EaseIn, "Ease in"), (Easing::EaseOut, "Ease out"), (Easing::Hold, "Hold")];
                let shown = names.iter().find(|(e, _)| *e == easing).map_or("Custom", |(_, n)| n);
                let combo = egui::ComboBox::from_id_salt("lut-easing").selected_text(shown).width(130.0).show_ui(ui, |ui| {
                    for (e, name) in names { ui.selectable_value(&mut easing, e, name); }
                });
                combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "How the intensity goes on from this keyframe"));
                if easing != k.easing { let t = editor.playhead(); editor.edit("Keyframe easing", |p| model::set_lut_keyframe_easing(p, id, easing, t)); }
            }
            if ui.small_button("Stop animating").on_hover_text("Keeps the intensity it has at the playhead").clicked() {
                let t = editor.playhead();
                editor.edit("Stop animating look", |p| model::set_lut_keyframing(p, id, false, t));
            }
        });
        if !inside {
            ui.horizontal(|ui| {
                hint(ui, "The playhead isn't on this clip.");
                if ui.small_button("Go to clip").clicked() { editor.pause(); editor.seek(clip.start); }
            });
        }
    }
}

/// The keyframe button: a diamond, filled when there is a keyframe at the playhead.
fn diamond_button(ui: &mut egui::Ui, filled: bool, label: &str, enabled: bool) -> bool {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(24.0, 22.0), if enabled { egui::Sense::click() } else { egui::Sense::hover() });
    let c = rect.center();
    let d = 5.5;
    let points = vec![c + egui::vec2(0.0, -d), c + egui::vec2(d, 0.0), c + egui::vec2(0.0, d), c + egui::vec2(-d, 0.0)];
    let colour = if !enabled { *theme::LINE } else if filled { theme::AMBER } else if r.hovered() { Color32::WHITE } else { *theme::TEXT_DIM };
    let fill = if filled { colour } else { Color32::TRANSPARENT };
    ui.painter().add(egui::Shape::convex_polygon(points, fill, egui::Stroke::new(1.5_f32, colour)));
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, label));
    r.on_hover_text(label).clicked()
}

/// A built-in look shown on a small sample landscape (the same one for every look, so they are easy to compare).
fn look_tile(ui: &mut egui::Ui, look: BuiltInLook, chosen: bool, width: f32) -> egui::Response {
    tile(ui, look.title(), |c| look.transform(c), chosen, width)
}

/// A look's name under the sample landscape drawn through `transform`.
fn tile(ui: &mut egui::Ui, title: &str, transform: impl Fn([f64; 3]) -> [f64; 3], chosen: bool, width: f32) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, width * 0.55 + 24.0), egui::Sense::click());
    let p = ui.painter();
    p.rect_filled(rect, crate::ui::theme::corner(5), if r.hovered() { theme::HOVER } else { theme::RAISED });
    let picture = Rect::from_min_size(rect.min + egui::vec2(5.0, 5.0), egui::vec2(width - 10.0, width * 0.55 - 6.0));
    sample(p, picture, &transform);
    let words = if chosen { format!("{}  {title}", icons::CHECK) } else { title.to_string() };
    p.text(Pos2::new(rect.left() + 7.0, rect.bottom() - 11.0), egui::Align2::LEFT_CENTER, words, egui::FontId::proportional(12.5),
        if chosen { theme::ACCENT } else { *theme::TEXT });
    if chosen { p.rect_stroke(rect, crate::ui::theme::corner(5), egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Inside); }
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, chosen, title));
    r
}

/// The sample landscape of the iPad's look browser: a sky, a sun, a ridge and water, each colour through the look.
fn sample(p: &egui::Painter, rect: Rect, transform: &impl Fn([f64; 3]) -> [f64; 3]) {
    let colour = |c: [f64; 3]| {
        let o = transform(c).map(|v| (v.clamp(0.0, 1.0) * 255.0).round() as u8);
        Color32::from_rgb(o[0], o[1], o[2])
    };
    let (w, h) = (rect.width(), rect.height());
    let at = |x: f32, y: f32| Pos2::new(rect.left() + x * w, rect.top() + y * h);
    // The sky: a gradient in bands, from blue at the top through pink to orange.
    let stops = [[0.13, 0.35, 0.61], [0.81, 0.66, 0.6], [1.0, 0.6, 0.25]];
    let bands = 12;
    for i in 0..bands {
        let t = (i as f64 + 0.5) / bands as f64;
        let (a, b, k) = if t < 0.5 { (stops[0], stops[1], t * 2.0) } else { (stops[1], stops[2], t * 2.0 - 1.0) };
        let c = [0, 1, 2].map(|j| a[j] + (b[j] - a[j]) * k);
        let y0 = 0.75 * i as f32 / bands as f32;
        p.rect_filled(Rect::from_min_max(at(0.0, y0), at(1.0, y0 + 0.75 / bands as f32 + 0.01)), 0, colour(c));
    }
    p.circle_filled(at(0.68, 0.3) + egui::vec2(h * 0.17, h * 0.17), h * 0.17, colour([1.0, 0.96, 0.78]));
    let ridge = [at(0.0, 0.65), at(0.26, 0.29), at(0.64, 0.71), at(1.0, 0.53), at(1.0, 1.0), at(0.0, 1.0)];
    // Drawn as two convex parts, as egui fills convex shapes.
    p.add(egui::Shape::convex_polygon(vec![ridge[0], ridge[1], ridge[2], at(0.64, 1.0), ridge[5]], colour([0.18, 0.23, 0.35]), egui::Stroke::NONE));
    p.add(egui::Shape::convex_polygon(vec![at(0.64, 0.71), ridge[3], ridge[4], at(0.64, 1.0)], colour([0.18, 0.23, 0.35]), egui::Stroke::NONE));
    p.rect_filled(Rect::from_min_max(at(0.0, 0.74), at(1.0, 1.0)), 0, colour([0.14, 0.45, 0.48]));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cube_files_are_checked_as_on_the_ipad() {
        let text = "\u{feff}TITLE \"Swap # red\"\n# a comment\nLUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n\
                    0 0 0\n0 0 1\n0 1 0\n0 1 1\n1 0 0\n1 0 1\n1 1 0\n1 1 1\n";
        assert_eq!(read_cube(text).unwrap(), (Some("Swap # red".into()), true, 2));
        assert_eq!(read_cube("LUT_1D_SIZE 3\r\nLUT_1D_INPUT_RANGE 0 2\r\n0 0 0\r\n0.5 1 0.25\r\n1 1 1\r\n").unwrap(), (None, false, 3));
        assert!(read_cube("0 0 0\n").unwrap_err().contains("before LUT_3D_SIZE"));
        assert!(read_cube("hello").unwrap_err().contains("isn't a .cube"));
        assert!(read_cube("LUT_3D_SIZE 99\n").unwrap_err().contains("isn't supported"));
        assert!(read_cube("LUT_3D_SIZE 2\n0 0 0\n").unwrap_err().contains("needs 8"));
        assert!(read_cube("LUT_1D_SIZE 2\n0 0\n").unwrap_err().contains("3 numbers"));
        assert!(read_cube("LUT_1D_SIZE 2\nDOMAIN_MIN 1 1 1\n0 0 0\n1 1 1\n").unwrap_err().contains("DOMAIN_MIN"));
        assert!(read_cube("LUT_1D_SIZE 2\n0 0 0\n1 1 x\n").unwrap_err().contains("isn't a number"));
    }

    #[test]
    fn a_folder_of_cube_files_is_imported_in_name_order_and_bad_ones_are_named() {
        let root = std::env::temp_dir().join(format!("color-luts-folder-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let packs = root.join("Pack");
        std::fs::create_dir_all(&packs).unwrap();
        std::fs::write(packs.join("b look.cube"), "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n").unwrap();
        std::fs::write(packs.join("a look.CUBE"), "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n").unwrap();
        std::fs::write(packs.join("broken.cube"), "nonsense").unwrap();
        std::fs::write(packs.join("notes.txt"), "not a look").unwrap();
        let looks = folder(&root.join("Project"));
        let (added, skipped) = import_folder(&packs, &looks);
        assert_eq!(added.iter().map(|i| i.name.as_str()).collect::<Vec<_>>(), ["a look", "b look"]);
        assert_eq!(skipped, vec!["broken.cube".to_string()]);
        assert_eq!(list(&looks).len(), 2);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn importing_copies_into_the_project_and_lists_it() {
        let root = std::env::temp_dir().join(format!("color-luts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let source = root.join("Kodak look.cube");
        std::fs::write(&source, "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n").unwrap();
        let looks = folder(&root.join("Project"));
        let item = import(&source, &looks).unwrap();
        assert_eq!((item.name.as_str(), item.size, item.is_3d), ("Kodak look", 2, false));
        assert!(uuid_like(&item.id) && item.id == item.id.to_uppercase());
        assert!(file(&looks, &item.id).is_file());
        assert_eq!(list(&looks), vec![item.clone()]);
        // The index is what the iPad reads: no title key when the file has none.
        let index: serde_json::Value = serde_json::from_slice(&std::fs::read(index_file(&looks)).unwrap()).unwrap();
        assert_eq!(index[0], serde_json::json!({"id": item.id, "name": "Kodak look", "size": 2, "is3D": false}));
        // A file put there by hand is listed too; a bad file isn't imported.
        let stray = "0A1B2C3D-0000-4000-8000-000000000001";
        std::fs::write(file(&looks, stray), "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n").unwrap();
        assert_eq!(list(&looks).len(), 2);
        std::fs::write(root.join("bad.cube"), "nonsense").unwrap();
        assert!(import(&root.join("bad.cube"), &looks).is_err());
        remove(&looks, &item.id).unwrap();
        assert_eq!(list(&looks).iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), vec![stray]);
        let _ = std::fs::remove_dir_all(&root);
    }
}
