//! Censoring through the session, as SessionTests.testAutoCensorBleepsTheSoundAndMasksTheCaption in Swift.

use editor_core::session::Session;
use editor_core::*;
use serde_json::{json, Value};

fn ok(s: &mut Session, request: Value) -> Value {
    let answer: Value = serde_json::from_str(&s.handle(&request.to_string())).unwrap();
    assert_eq!(answer["ok"], true, "{request}: {}", answer["error"]);
    assert!(s.project().problems().is_empty());
    answer
}

#[test]
fn auto_censor_bleeps_the_sound_and_masks_the_caption() {
    let mut s = Session::default();
    let second = Time::PER_SECOND;
    ok(&mut s, json!({"op": "new"}));
    let video = json!({"id": Id::new(), "name": "clip.mp4", "kind": "video", "fileName": "clip.mp4", "duration": 10 * second,
                       "width": 1920, "height": 1080, "hasAudio": true});
    ok(&mut s, json!({"op": "addMedia", "media": [video], "time": 0}));
    let words: Vec<Value> = ["oh", "Fuck!", "this", "shit"].iter().enumerate()
        .map(|(i, w)| json!({"text": w, "start": i as i64 * second, "duration": second / 2})).collect();
    ok(&mut s, json!({"op": "addTrack", "kind": "video"}));
    let captions = s.project().tracks.iter().find(|t| t.kind == TrackKind::Video && t.clips.is_empty()).unwrap().id;
    ok(&mut s, json!({"op": "insertTitle", "time": 0, "trackID": captions, "title": {
        "text": "oh Fuck! this shit", "fontName": "Futura-Medium", "size": 0.08, "alignment": "center",
        "color": {"red": 1, "green": 1, "blue": 1, "alpha": 1}, "background": {"red": 0, "green": 0, "blue": 0, "alpha": 0},
        "words": words}}));
    ok(&mut s, json!({"op": "autoCensor", "transcript": {"mediaID": Id::new(), "locale": "en", "words": words},
                      "cleanup": {"profanity": "mask"}, "censorSound": "bleep", "pitch": 99999}));
    let sound = s.project().tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().clips[0].clone();
    let censors = sound.censors();
    assert_eq!(censors.len(), 2);
    assert_eq!(censors[0].pitch, 4000.0, "kept in range");
    let caption = s.project().tracks.iter().flat_map(|t| &t.clips).find_map(|c| c.title_content()).unwrap();
    assert_eq!(caption.text, "oh F***! this s***");
    let refused: Value = serde_json::from_str(&s.handle(&json!({"op": "autoCensor", "transcript": {"mediaID": Id::new(), "words": words},
        "censorSound": "custom"}).to_string())).unwrap();
    assert_eq!(refused["ok"], false, "a custom sound needs its samples");
}
