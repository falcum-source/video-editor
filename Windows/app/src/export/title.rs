//! A title's look as the export draws it, read from the clip's TitleContent (Looks.swift): its words, font, size,
//! colour, alignment and the box behind it. Outlines, shadows, highlights and animations are not drawn yet: the
//! title is shown as it looks at rest.

use serde_json::Value;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Align { Leading, Center, Trailing }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Backdrop { None, Box, Pill }

#[derive(Clone, Debug, PartialEq)]
pub struct TitleLook {
    /// As shown (in capitals when the title asks for them).
    pub text: String,
    /// Windows font families to try in order, then the weight (400 regular … 900 black).
    pub families: Vec<&'static str>,
    pub weight: u32,
    pub italic: bool,
    /// The letters' size as a fraction of the frame's height.
    pub size: f64,
    /// Red, green, blue, alpha, 0…1.
    pub color: [f32; 4],
    pub align: Align,
    pub background: [f32; 4],
    pub backdrop: Backdrop,
}

impl TitleLook {
    /// Reads a clip's `title`. A missing or odd value gets the default look of a new title (white, centred).
    pub fn read(title: Option<&Value>) -> TitleLook {
        let empty = Value::Null;
        let v = title.unwrap_or(&empty);
        let mut text = v.get("text").and_then(Value::as_str).unwrap_or("").to_string();
        if v.get("uppercase").and_then(Value::as_bool) == Some(true) { text = text.to_uppercase(); }
        let font = v.get("fontName").and_then(Value::as_str).unwrap_or("HelveticaNeue-Bold");
        let (families, weight, italic) = windows_font(font);
        let size = v.get("size").and_then(Value::as_f64).filter(|s| s.is_finite()).unwrap_or(0.08).clamp(0.01, 1.0);
        let align = match v.get("alignment").and_then(Value::as_str) {
            Some("leading") => Align::Leading,
            Some("trailing") => Align::Trailing,
            _ => Align::Center,
        };
        let backdrop = match v.get("backgroundStyle").and_then(Value::as_str) {
            Some("none") => Backdrop::None,
            Some("pill") => Backdrop::Pill,
            _ => Backdrop::Box,
        };
        TitleLook {
            text, families, weight, italic, size, align, backdrop,
            color: rgba(v.get("color")).unwrap_or([1.0; 4]),
            background: rgba(v.get("background")).unwrap_or([0.0; 4]),
        }
    }

    /// The letters' size in pixels for a frame this high (never below 4, as on the iPad).
    pub fn font_size(&self, frame_height: u32) -> f32 { (frame_height as f64 * self.size).max(4.0) as f32 }
}

fn rgba(v: Option<&Value>) -> Option<[f32; 4]> {
    let v = v?;
    let c = |k: &str| v.get(k).and_then(Value::as_f64).map(|x| x.clamp(0.0, 1.0) as f32);
    Some([c("red")?, c("green")?, c("blue")?, c("alpha").unwrap_or(1.0)])
}

/// The Windows fonts nearest to an iPad font (by its PostScript name, as TitleFont.choices lists them), with a
/// weight and slant. Unknown names get a bold system font, as on the iPad.
pub fn windows_font(post_script: &str) -> (Vec<&'static str>, u32, bool) {
    let lower = post_script.to_ascii_lowercase();
    let family: Vec<&'static str> = if lower.starts_with("georgia") {
        vec!["Georgia"]
    } else if lower.starts_with("menlo") || lower.contains("courier") || lower.contains("mono") {
        vec!["Consolas", "Courier New"]
    } else if lower.starts_with("americantypewriter") {
        vec!["Courier New"]
    } else if lower.starts_with("markerfelt") || lower.starts_with("chalkboard") {
        vec!["Comic Sans MS", "Segoe Print"]
    } else if lower.starts_with("arialrounded") {
        vec!["Arial Rounded MT Bold", "Arial"]
    } else if lower.contains("condensed") || lower.contains("impact") {
        vec!["Impact", "Bahnschrift"]
    } else if lower.starts_with("helvetica") || lower.starts_with("arial") {
        vec!["Arial", "Segoe UI"]
    } else if lower.starts_with("times") {
        vec!["Times New Roman"]
    } else {
        vec!["Segoe UI"]
    };
    let style = lower.rsplit_once('-').map(|(_, s)| s).unwrap_or("");
    let weight = if lower.contains("impact") || style.contains("condensedextrabold") {
        400 // Impact is heavy as it is.
    } else if style.contains("black") {
        900
    } else if style.contains("heavy") || style.contains("extrabold") {
        800
    } else if style.contains("demibold") || style.contains("semibold") {
        600
    } else if style.contains("bold") || lower.ends_with("bold") || style.contains("wide") {
        700
    } else if style.contains("medium") {
        500
    } else if style.contains("light") {
        300
    } else if style.is_empty() && family == ["Segoe UI"] {
        700
    } else {
        400
    };
    (family, weight, style.contains("italic") || style.contains("oblique"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_new_titles_look() {
        let look = TitleLook::read(Some(&editor_core::title::default_title("Hello")));
        assert_eq!(look.text, "Hello");
        assert_eq!(look.families, vec!["Arial", "Segoe UI"]);
        assert_eq!(look.weight, 700);
        assert_eq!(look.color, [1.0; 4]);
        assert_eq!(look.align, Align::Center);
        assert_eq!(look.background[3], 0.0);
        assert!((look.font_size(1080) - 86.4).abs() < 1e-3);
    }

    #[test]
    fn odd_values_fall_back() {
        let look = TitleLook::read(None);
        assert_eq!(look.text, "");
        assert_eq!(look.size, 0.08);
        let look = TitleLook::read(Some(&json!({"text": "a", "size": 9, "uppercase": true, "alignment": "trailing",
            "backgroundStyle": "pill", "color": {"red": 2, "green": 0, "blue": 0}})));
        assert_eq!(look.text, "A");
        assert_eq!(look.size, 1.0);
        assert_eq!(look.align, Align::Trailing);
        assert_eq!(look.backdrop, Backdrop::Pill);
        assert_eq!(look.color, [1.0, 0.0, 0.0, 1.0]);
        assert_eq!(look.font_size(10), 10.0);
    }

    #[test]
    fn fonts() {
        assert_eq!(windows_font("AvenirNext-Heavy"), (vec!["Segoe UI"], 800, false));
        assert_eq!(windows_font("AvenirNext-DemiBold").1, 600);
        assert_eq!(windows_font("Futura-CondensedExtraBold").0[0], "Impact");
        assert_eq!(windows_font("Futura-Medium"), (vec!["Segoe UI"], 500, false));
        assert_eq!(windows_font("Georgia-Bold"), (vec!["Georgia"], 700, false));
        assert_eq!(windows_font("Menlo-Bold").0[0], "Consolas");
        assert_eq!(windows_font("MarkerFelt-Wide").0[0], "Comic Sans MS");
        assert_eq!(windows_font("ArialRoundedMTBold"), (vec!["Arial Rounded MT Bold", "Arial"], 700, false));
        assert_eq!(windows_font("Something"), (vec!["Segoe UI"], 700, false));
        assert!(windows_font("Georgia-BoldItalic").2);
    }
}
