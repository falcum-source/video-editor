//! The same checks as LayoutTests in Core/Tests/EditorCoreTests/SceneToolTests.swift.

use editor_core::layouts::*;
use editor_core::*;
use serde_json::{json, Value};

fn s(seconds: f64) -> Time { Time::seconds(seconds) }

fn close(a: f64, b: f64) { assert!((a - b).abs() < 1e-6, "{a} != {b}"); }

/// makeProject() of EditTests.swift, with a second video track.
fn project(width: i64, height: i64) -> (Project, Id, Id, Id) {
    let mut p = Project::new("Test");
    let video: MediaItem = serde_json::from_value(json!({"id": Id::new(), "name": "clip", "kind": "video",
        "fileName": "clip.mov", "duration": s(10.0), "width": 1920, "height": 1080,
        "frameRate": {"numerator": 30, "denominator": 1}, "hasAudio": true})).unwrap();
    let id = video.id;
    p.media = vec![video];
    p.settings = ProjectSettings { width, height, frame_rate: FrameRate::FPS30, ..ProjectSettings::default() };
    let v1 = p.tracks[0].id;
    let v2 = p.add_track(TrackKind::Video);
    (p, id, v1, v2)
}

fn insert(p: &mut Project, media: Id, track: Id) -> Clip { p.insert(media, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap() }

fn value(mask: &Value, key: &str) -> f64 { mask[key]["value"].as_f64().unwrap() }

fn shown(mask: &Value) -> PictureBox {
    PictureBox::new(value(mask, "centerX"), value(mask, "centerY"), value(mask, "width"), value(mask, "height"))
}

/// Where the shown part's corners land in the frame (frame shares from the top-left corner).
fn shown_corners(p: &Project, clip: &Clip, b: PictureBox) -> (f64, f64, f64, f64) {
    let a = p.frame_point(clip, b.center_x - b.width / 2.0, b.center_y - b.height / 2.0);
    let z = p.frame_point(clip, b.center_x + b.width / 2.0, b.center_y + b.height / 2.0);
    (a.0 + 0.5, a.1 + 0.5, z.0 + 0.5, z.1 + 0.5)
}

fn gap(g: f64) -> LayoutOptions { LayoutOptions { gap: g, ..LayoutOptions::SPLIT_SCREEN } }
fn none() -> Vec<String> { vec![] }

#[test]
fn cells() {
    let halves = SplitLayout::SideBySide.cells(1920, 1080, gap(0.0));
    assert_eq!(halves, [LayoutCell::new(0.0, 0.0, 0.5, 1.0), LayoutCell::new(0.5, 0.0, 0.5, 1.0)]);
    // A gap of 1 % of 1080 px between them.
    let gapped = SplitLayout::SideBySide.cells(1920, 1080, LayoutOptions::default());
    close((gapped[1].x - gapped[0].max_x()) * 1920.0, 10.8);
    close(gapped[1].max_x(), 1.0);
    // Margins all round.
    let grid = SplitLayout::Grid.cells(1000, 1000, LayoutOptions { gap: 0.1, margin: 0.05, ..LayoutOptions::SPLIT_SCREEN });
    assert_eq!(grid.len(), 4);
    close(grid[0].x, 0.05);
    close(grid[3].max_y(), 0.95);
    close(grid[1].x - grid[0].max_x(), 0.1);
    // One big and two small follows the frame's shape.
    let wide = SplitLayout::OneAndTwo.cells(1920, 1080, gap(0.0));
    assert_eq!(wide[0], LayoutCell::new(0.0, 0.0, 0.5, 1.0));
    let tall = SplitLayout::OneAndTwo.cells(1080, 1920, gap(0.0));
    assert_eq!(tall[0], LayoutCell::new(0.0, 0.0, 1.0, 0.5));
    assert_eq!(tall[2], LayoutCell::new(0.5, 0.5, 0.5, 0.5));
    for layout in SplitLayout::ALL {
        assert_eq!(layout.cells(1080, 1920, LayoutOptions::default()).len(), layout.cell_count());
    }
    let tall_settings = ProjectSettings { width: 1080, height: 1920, ..ProjectSettings::default() };
    assert_eq!(SplitLayout::two_up(&tall_settings), SplitLayout::Stacked);
    assert_eq!(SplitLayout::two_up(&ProjectSettings::default()), SplitLayout::SideBySide);
}

#[test]
fn side_by_side_fills_each_half() {
    let (mut p, video, v1, v2) = project(1920, 1080);
    let low = insert(&mut p, video, v1);
    let high = insert(&mut p, video, v2);
    assert_eq!(p.layout_candidates(s(1.0)), [high.id, low.id]);
    let ids = p.layout_candidates(s(1.0));
    p.apply_split_layout(SplitLayout::SideBySide, &ids, gap(0.0)).unwrap();
    let h = p.clip(high.id).unwrap().clone();
    close(h.transform.scale, 1.0);
    close(h.transform.x, -0.25);
    assert_eq!(h.masks.len(), 1);
    close(value(&h.masks[0], "width"), 0.5);
    close(value(&h.masks[0], "height"), 1.0);
    let c = shown_corners(&p, &h, shown(&h.masks[0]));
    close(c.0, 0.0); close(c.2, 0.5); close(c.1, 0.0); close(c.3, 1.0);
    close(p.clip(low.id).unwrap().transform.x, 0.25);
    assert_eq!(p.problems(), none());
    // Again with another layout: still one layout mask, and a feathered mask of the user's stays.
    let user = Id::new();
    let (t, i) = p.locate(high.id).unwrap();
    p.tracks[t].clips[i].masks.push(json!({"id": user, "shape": "ellipse", "inverted": false,
        "centerX": {"value": 0, "keyframes": []}, "centerY": {"value": 0, "keyframes": []},
        "width": {"value": 0.5, "keyframes": []}, "height": {"value": 0.5, "keyframes": []},
        "rotation": {"value": 0, "keyframes": []}, "feather": {"value": 20, "keyframes": []},
        "roundness": {"value": 0, "keyframes": []}, "opacity": {"value": 1, "keyframes": []}, "mode": "cut", "amount": 40}));
    p.apply_split_layout(SplitLayout::Stacked, &[high.id, low.id], LayoutOptions::default()).unwrap();
    let masks = &p.clip(high.id).unwrap().masks;
    assert_eq!(masks.len(), 2);
    assert!(masks.iter().any(|m| m["id"] == json!(user)));
    p.reset_layout(high.id).unwrap();
    assert_eq!(p.clip(high.id).unwrap().masks.iter().map(|m| m["id"].clone()).collect::<Vec<_>>(), [json!(user)]);
    assert_eq!(p.clip(high.id).unwrap().transform, ClipTransform::default());
}

#[test]
fn vertical_project_stacked() {
    let (mut p, video, v1, v2) = project(1080, 1920);
    let low = insert(&mut p, video, v1);
    let high = insert(&mut p, video, v2);
    p.apply_split_layout(SplitLayout::Stacked, &[high.id, low.id], gap(0.0)).unwrap();
    for (id, top) in [(high.id, 0.0), (low.id, 0.5)] {
        let clip = p.clip(id).unwrap();
        let c = shown_corners(&p, clip, shown(&clip.masks[0]));
        close(c.0, 0.0); close(c.2, 1.0); close(c.1, top); close(c.3, top + 0.5);
    }
    // A 16:9 picture filling a 1080 × 960 cell: its sides are cut.
    let m = &p.clip(high.id).unwrap().masks[0];
    close(value(m, "height"), 1.0);
    assert!(value(m, "width") < 0.7);
    assert_eq!(p.problems(), none());
}

#[test]
fn fit_inside_a_cell_needs_no_crop() {
    let (mut p, video, v1, _) = project(1920, 1080);
    let clip = insert(&mut p, video, v1);
    p.apply_split_layout(SplitLayout::SideBySide, &[clip.id], LayoutOptions { gap: 0.0, fill: false, ..LayoutOptions::SPLIT_SCREEN })
        .unwrap();
    let c = p.clip(clip.id).unwrap();
    close(c.transform.scale, 0.5);
    assert!(c.masks.is_empty());
}

#[test]
fn picture_in_picture_and_slide_in() {
    let (mut p, video, v1, v2) = project(1920, 1080);
    insert(&mut p, video, v1);
    let inset = insert(&mut p, video, v2);
    let options = LayoutOptions { margin: 0.05, roundness: 0.2, slide_in: Some(s(0.5)), ..LayoutOptions::SPLIT_SCREEN };
    p.apply_picture_in_picture(inset.id, LayoutCorner::BottomRight, 0.25, options).unwrap();
    let c = p.clip(inset.id).unwrap();
    close(c.transform.scale, 0.25);
    // 5 % of 1080 px from the bottom-right corner.
    close(c.transform.x, 0.5 - 54.0 / 1920.0 - 0.125);
    close(c.transform.y, 0.5 - 54.0 / 1080.0 - 0.125);
    assert_eq!(c.masks.len(), 1);
    close(value(&c.masks[0], "width"), 1.0);
    close(value(&c.masks[0], "roundness"), 0.2);
    // It slides in from the right over half a second.
    let x = c.keyframes["x"].as_array().unwrap();
    assert_eq!(x.iter().map(|k| k["time"].as_i64().unwrap()).collect::<Vec<_>>(), [0, s(0.5).0]);
    assert!(x[0]["value"].as_f64().unwrap() > 0.5);
    close(x[1]["value"].as_f64().unwrap(), c.transform.x);
    assert_eq!(x[0]["easing"], json!("easeOut"));
    assert_eq!(p.problems(), none());
}

#[test]
fn facecam() {
    let (mut p, video, v1, v2) = project(1920, 1080);
    insert(&mut p, video, v1);
    let cam = insert(&mut p, video, v2);
    let face = PictureBox::new(0.25, -0.2, 0.2, 0.3);
    p.apply_facecam(cam.id, Some(face), LayoutCorner::TopLeft, 0.2, LayoutShape::Circle, LayoutOptions::PICTURE_IN_PICTURE).unwrap();
    let c = p.clip(cam.id).unwrap();
    assert_eq!(c.masks[0]["shape"], json!("ellipse"));
    // The face's centre is the cell's centre, and the cell is square in pixels.
    let cell = p.picture_in_picture_cell(c, LayoutCorner::TopLeft, 0.2, Some(face), LayoutShape::Circle,
                                         LayoutOptions::PICTURE_IN_PICTURE.margin);
    close(cell.width * 1920.0, cell.height * 1080.0);
    let centre = p.frame_point(c, value(&c.masks[0], "centerX"), value(&c.masks[0], "centerY"));
    close(centre.0 + 0.5, cell.center_x());
    close(centre.1 + 0.5, cell.center_y());
    assert_eq!(p.problems(), none());
}

#[test]
fn facecam_split_for_vertical_video() {
    let (mut p, video, v1, _) = project(1080, 1920);
    let game = insert(&mut p, video, v1);
    let face = PictureBox::new(0.35, 0.3, 0.25, 0.3);
    let copy_id = p.apply_facecam_split(game.id, face, None, 0.4, gap(0.0)).unwrap();
    let copy = p.clip(copy_id).unwrap();
    assert!(copy.muted);
    assert_eq!(copy.link_id, None);
    assert_eq!(copy.range(), game.range());
    // On a video track above the game.
    let copy_track = p.tracks.iter().position(|t| t.clips.iter().any(|c| c.id == copy_id)).unwrap();
    assert!(copy_track > p.tracks.iter().position(|t| t.id == v1).unwrap());
    // The face fills the top 40 %, the game the rest.
    let top = shown_corners(&p, copy, shown(&copy.masks[0]));
    close(top.1, 0.0); close(top.3, 0.4); close(top.0, 0.0); close(top.2, 1.0);
    let g = p.clip(game.id).unwrap();
    let bottom = shown_corners(&p, g, shown(&g.masks[0]));
    close(bottom.1, 0.4); close(bottom.3, 1.0);
    // The sound still plays once, from the game's linked sound clip.
    let sound_clips: usize = p.tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| t.clips.len()).sum();
    assert_eq!(sound_clips, 1);
    assert_eq!(p.problems(), none());
}

#[test]
fn refusals() {
    let (mut p, video, v1, _) = project(1920, 1080);
    let clip = insert(&mut p, video, v1);
    let sound = p.linked_clips(clip.id).into_iter().find(|c| c.id != clip.id).unwrap().id;
    assert_eq!(p.apply_picture_in_picture(sound, LayoutCorner::TopLeft, 0.33, LayoutOptions::PICTURE_IN_PICTURE),
               Err(EditError::WrongTrackKind));
    assert_eq!(p.apply_split_layout(SplitLayout::Grid, &[], LayoutOptions::default()), Err(EditError::NoSuchClip));
    p.tracks[0].locked = true;
    let before = p.clone();
    assert_eq!(p.apply_split_layout(SplitLayout::SideBySide, &[clip.id], LayoutOptions::default()), Err(EditError::TrackLocked));
    assert_eq!(p, before);
}

#[test]
fn the_layout_mask_id_is_the_ipads() {
    // UUID.derived(clipID, "layoutMask"…1), the same on both sides for the same clip.
    let clip = Id::parse("00000000-0000-4000-8000-000000000001").unwrap();
    assert_eq!(Project::layout_mask_id(clip), Project::layout_mask_id(clip));
    assert_ne!(Project::layout_mask_id(clip), Project::layout_mask_id(Id::new()));
}

#[test]
fn a_facecam_comes_out_as_on_the_ipad() {
    // Printed by the Swift core for the same project and edit.
    let clip = Id::parse("00000000-0000-4000-8000-000000000001").unwrap();
    assert_eq!(Project::layout_mask_id(clip).to_string(), "8FED31D4-4687-572F-9D8A-BC8A5E2D26E4");
    let (mut p, video, v1, v2) = project(1920, 1080);
    insert(&mut p, video, v1);
    let inset = p.insert(video, v2, s(1.0), PlaceMode::NearestFree, true).unwrap();
    p.apply_facecam(inset.id, Some(PictureBox::new(0.25, -0.2, 0.2, 0.3)), LayoutCorner::BottomRight, 0.3, LayoutShape::Rounded,
                    LayoutOptions { margin: 0.05, roundness: 0.3, slide_in: Some(s(0.75)), ..LayoutOptions::SPLIT_SCREEN }).unwrap();
    let c = p.clip(inset.id).unwrap();
    assert_eq!(serde_json::to_value(c.transform).unwrap(),
               json!({"fit":"fit","rotation":0.0,"scale":1.5,"x":-0.05312499999999998,"y":0.5249999999999999}));
    let mut mask = c.masks[0].clone();
    mask["id"] = json!(clip);
    let swift: Value = serde_json::from_str(r#"{"amount":40,"centerX":{"keyframes":[],"value":0.25},"centerY":{"keyframes":[],"value":-0.2},"feather":{"keyframes":[],"value":0},"height":{"keyframes":[],"value":0.3},"id":"00000000-0000-4000-8000-000000000001","inverted":false,"mode":"cut","opacity":{"keyframes":[],"value":1},"rotation":{"keyframes":[],"value":0},"roundness":{"keyframes":[],"value":0.3},"shape":"rectangle","width":{"keyframes":[],"value":0.2}}"#).unwrap();
    let numbers = |v: &Value| serde_json::to_string(v).unwrap().replace(".0,", ",").replace(".0}", "}");
    assert_eq!(numbers(&mask), numbers(&swift));
    assert_eq!(numbers(&c.keyframes["x"]),
               numbers(&json!([{"easing":"easeOut","time":0,"value":0.29500000000000004},{"easing":"linear","time":540960000,"value":-0.05312499999999998}])));
}
