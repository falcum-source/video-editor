//! The suggestion when the first video on the timeline is HDR and the project's dynamic range was never chosen
//! (`Project::suggested_dynamic_range`, as on the iPad): "This video is HDR", with "Make project HDR" and "Keep
//! SDR" in the status bar. Either answer counts as a choice, so it isn't asked again. One undo step.

use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::hdr::ProjectDynamicRange;
use egui::RichText;

/// What to offer, if anything: the HDR the project could switch to.
pub fn offered(editor: &Editor) -> Option<ProjectDynamicRange> {
    let p = editor.root_project();
    p.suggested_dynamic_range(p.settings.dynamic_range, p.settings.dynamic_range_chosen)
}

/// Makes the project HDR (`range`) or keeps it SDR; either way it counts as chosen.
pub fn answer(editor: &mut Editor, range: ProjectDynamicRange) {
    editor.edit(if range.is_hdr() { "Make project HDR" } else { "Make project SDR" }, |p| { p.set_dynamic_range(range); Ok(()) });
}

/// The status bar's question, when there is one. Gives the answer clicked (apply it with `answer`).
pub fn suggestion(ui: &mut egui::Ui, editor: &Editor) -> Option<ProjectDynamicRange> {
    let range = offered(editor)?;
    let mut chosen = None;
    ui.label(RichText::new("This video is HDR").color(theme::AMBER).size(theme::SMALL_SIZE))
        .on_hover_text("The first video on the timeline was recorded in HDR. An HDR project keeps its highlights; an SDR one brings them down for every screen.");
    if widgets::accent_button(ui, &format!("Make project {}", range.title()), "Draw and export the project in HDR (one undo step)", true).clicked() {
        chosen = Some(range);
    }
    if widgets::plain_button(ui, "Keep SDR", "Keep the project in SDR and stop asking", true).clicked() {
        chosen = Some(ProjectDynamicRange::Sdr);
    }
    ui.separator();
    chosen
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::hdr::{set_media_color, ColorPrimariesKind, MediaColorInfo, TransferFunction};
    use editor_core::{Clip, MediaItem, MediaKind, Time};

    fn editor_with(transfer: TransferFunction) -> Editor {
        let mut p = editor_core::Project::new("HDR");
        let mut item = MediaItem { id: Default::default(), name: "a.mov".into(), kind: MediaKind::Video, file_name: "a.mov".into(),
            duration: Time::seconds(5.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        set_media_color(&mut item, Some(MediaColorInfo { transfer, primaries: ColorPrimariesKind::Rec2020, dolby_vision: false, bit_depth: Some(10) }));
        p.tracks[0].clips.push(Clip::new(item.id, Time::ZERO, Time::seconds(5.0)));
        p.media.push(item);
        Editor::new(std::env::temp_dir().join("destinova-hdr-prompt"), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}))
    }

    #[test]
    fn an_hdr_video_offers_hdr_once() {
        let mut e = editor_with(TransferFunction::Pq);
        assert_eq!(offered(&e), Some(ProjectDynamicRange::Pq));
        answer(&mut e, ProjectDynamicRange::Sdr);
        assert_eq!(offered(&e), None, "declined: not asked again");
        assert_eq!(e.project().settings.dynamic_range, ProjectDynamicRange::Sdr);
        let mut e = editor_with(TransferFunction::Hlg);
        assert_eq!(offered(&e), Some(ProjectDynamicRange::Hlg));
        answer(&mut e, ProjectDynamicRange::Hlg);
        assert_eq!((e.project().settings.dynamic_range, offered(&e)), (ProjectDynamicRange::Hlg, None));
        assert!(editor_with(TransferFunction::Sdr).root_project().suggested_dynamic_range(ProjectDynamicRange::Sdr, false).is_none());
    }
}
