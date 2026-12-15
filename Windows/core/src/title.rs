//! Titles: their words and look (TitleContent in Looks.swift). This app shows the words; their look is edited on
//! the iPad for now, so it is kept as it is read.

use serde_json::{json, Value};

/// A new title's content, with the look a new title gets on the iPad.
pub fn default_title(text: &str) -> Value {
    json!({
        "text": text,
        "fontName": "HelveticaNeue-Bold",
        "size": 0.08,
        "color": {"red": 1, "green": 1, "blue": 1, "alpha": 1},
        "alignment": "center",
        "background": {"red": 0, "green": 0, "blue": 0, "alpha": 0},
        // The rest of what the iPad writes for a new title (TitleContent(text:)).
        "animation": {"inDuration": 211_680_000, "inStyle": "none", "outDuration": 141_120_000, "outStyle": "none"},
        "backgroundStyle": "box", "outlineWidth": 0.08, "shadowOffsetX": 0, "shadowOffsetY": 0.06, "shadowRadius": 0.15,
        "uppercase": false, "words": [],
    })
}
