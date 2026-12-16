//! Automatic captions with OpenAI's Whisper (large-v3-turbo, MIT), run on this computer through ONNX Runtime
//! (on the graphics card with DirectML where it can), the same runtime Remove background uses. It hears game audio,
//! music and several languages far better than Windows' own dictation, which stays the fallback when Whisper's
//! files aren't there (Clip ▸ Get the cutout models offers them, and Generate captions asks once).
//!
//! The parts: `mel` (the sound as the model hears it), `tokens` (its vocabulary), `decode` (choosing words and
//! times), and on Windows `onnx` (the model itself, with its attention cache).

pub mod decode;

/// The languages Whisper hears (code, name): the main ones first, then the rest by name.
pub fn languages() -> Vec<(&'static str, &'static str)> {
    const MAIN: [&str; 10] = ["en", "nl", "de", "fr", "es", "it", "pt", "pl", "ru", "tr"];
    let mut main: Vec<_> = MAIN.iter().filter_map(|m| ALL_LANGUAGES.iter().find(|l| l.0 == *m).copied()).collect();
    let mut rest: Vec<_> = ALL_LANGUAGES.iter().filter(|l| !MAIN.contains(&l.0)).copied().collect();
    rest.sort_by_key(|l| l.1);
    main.extend(rest);
    main
}

const ALL_LANGUAGES: [(&str, &str); 99] = [
    ("en", "English"), ("zh", "Chinese"), ("de", "German"), ("es", "Spanish"), ("ru", "Russian"), ("ko", "Korean"), ("fr", "French"),
    ("ja", "Japanese"), ("pt", "Portuguese"), ("tr", "Turkish"), ("pl", "Polish"), ("ca", "Catalan"), ("nl", "Dutch"), ("ar", "Arabic"),
    ("sv", "Swedish"), ("it", "Italian"), ("id", "Indonesian"), ("hi", "Hindi"), ("fi", "Finnish"), ("vi", "Vietnamese"), ("he", "Hebrew"),
    ("uk", "Ukrainian"), ("el", "Greek"), ("ms", "Malay"), ("cs", "Czech"), ("ro", "Romanian"), ("da", "Danish"), ("hu", "Hungarian"),
    ("ta", "Tamil"), ("no", "Norwegian"), ("th", "Thai"), ("ur", "Urdu"), ("hr", "Croatian"), ("bg", "Bulgarian"), ("lt", "Lithuanian"),
    ("la", "Latin"), ("mi", "Maori"), ("ml", "Malayalam"), ("cy", "Welsh"), ("sk", "Slovak"), ("te", "Telugu"), ("fa", "Persian"),
    ("lv", "Latvian"), ("bn", "Bengali"), ("sr", "Serbian"), ("az", "Azerbaijani"), ("sl", "Slovenian"), ("kn", "Kannada"),
    ("et", "Estonian"), ("mk", "Macedonian"), ("br", "Breton"), ("eu", "Basque"), ("is", "Icelandic"), ("hy", "Armenian"),
    ("ne", "Nepali"), ("mn", "Mongolian"), ("bs", "Bosnian"), ("kk", "Kazakh"), ("sq", "Albanian"), ("sw", "Swahili"), ("gl", "Galician"),
    ("mr", "Marathi"), ("pa", "Punjabi"), ("si", "Sinhala"), ("km", "Khmer"), ("sn", "Shona"), ("yo", "Yoruba"), ("so", "Somali"),
    ("af", "Afrikaans"), ("oc", "Occitan"), ("ka", "Georgian"), ("be", "Belarusian"), ("tg", "Tajik"), ("sd", "Sindhi"), ("gu", "Gujarati"),
    ("am", "Amharic"), ("yi", "Yiddish"), ("lo", "Lao"), ("uz", "Uzbek"), ("fo", "Faroese"), ("ht", "Haitian Creole"), ("ps", "Pashto"),
    ("tk", "Turkmen"), ("nn", "Nynorsk"), ("mt", "Maltese"), ("sa", "Sanskrit"), ("lb", "Luxembourgish"), ("my", "Myanmar"), ("bo", "Tibetan"),
    ("tl", "Tagalog"), ("mg", "Malagasy"), ("as", "Assamese"), ("tt", "Tatar"), ("haw", "Hawaiian"), ("ln", "Lingala"), ("ha", "Hausa"),
    ("ba", "Bashkir"), ("jw", "Javanese"), ("su", "Sundanese"),
];
pub mod mel;
pub mod tokens;
#[cfg(any(windows, feature = "onnx"))]
pub mod onnx;

use std::path::{Path, PathBuf};

/// Where Whisper's files are kept, inside the models folder.
pub const FOLDER: &str = "whisper";
pub const ENCODER: &str = "encoder_model_fp16.onnx";
pub const DECODER: &str = "decoder_model_merged_fp16.onnx";
pub const VOCABULARY: &str = "vocab.json";
pub const ADDED: &str = "added_tokens.json";

/// Whisper's files and ONNX Runtime, when all are there.
#[derive(Clone, Debug, PartialEq)]
pub struct WhisperFiles { pub runtime: PathBuf, pub encoder: PathBuf, pub decoder: PathBuf, pub vocabulary: PathBuf, pub added: PathBuf }

/// Looks in the models folders (the cutout's: next to the app, then %LOCALAPPDATA%).
pub fn find() -> Option<WhisperFiles> {
    let runtime = super::subject_masks::find_models().map(|m| m.runtime).or_else(find_runtime)?;
    super::subject_masks::model_folders().into_iter().find_map(|dir| files_in(&dir, &runtime))
}

fn find_runtime() -> Option<PathBuf> {
    let name = if cfg!(windows) { "onnxruntime.dll" } else { "libonnxruntime.so" };
    super::subject_masks::model_folders().into_iter().map(|d| d.join(name)).find(|p| p.is_file())
}

fn files_in(dir: &Path, runtime: &Path) -> Option<WhisperFiles> {
    let w = dir.join(FOLDER);
    let f = WhisperFiles { runtime: runtime.to_path_buf(), encoder: w.join(ENCODER), decoder: w.join(DECODER),
                           vocabulary: w.join(VOCABULARY), added: w.join(ADDED) };
    [&f.encoder, &f.decoder, &f.vocabulary, &f.added].iter().all(|p| p.is_file()).then_some(f)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn files_are_found_only_when_all_are_there() {
        let dir = std::env::temp_dir().join(format!("destinova-whisper-{}", editor_core::Id::new()));
        std::fs::create_dir_all(dir.join(FOLDER)).unwrap();
        let rt = dir.join("onnxruntime.dll");
        for name in [ENCODER, DECODER, VOCABULARY] { std::fs::write(dir.join(FOLDER).join(name), b"x").unwrap(); }
        assert!(files_in(&dir, &rt).is_none());
        std::fs::write(dir.join(FOLDER).join(ADDED), b"{}").unwrap();
        assert_eq!(files_in(&dir, &rt).unwrap().decoder, dir.join(FOLDER).join(DECODER));
        let _ = std::fs::remove_dir_all(dir);
    }
}
