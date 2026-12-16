//! Whisper's tokens: the byte-level BPE vocabulary (GPT-2's way of writing bytes as printable characters) from
//! `vocab.json`, the special tokens from `added_tokens.json` (start, end, the languages, the tasks, the times), and
//! turning the model's tokens back into text. Nothing is encoded: the model is only ever given special tokens.

use std::collections::HashMap;

pub const END: u32 = 50257;
pub const START: u32 = 50258;
pub const FIRST_LANGUAGE: u32 = 50259;
pub const TRANSLATE: u32 = 50359;
pub const TRANSCRIBE: u32 = 50360;
/// How sure the model is that nothing is said, read at the start token.
pub const NO_SPEECH: u32 = 50363;
pub const NO_TIMESTAMPS: u32 = 50364;
/// `<|0.00|>`; each next one 0.02 s later, up to `<|30.00|>`.
pub const FIRST_TIME: u32 = 50365;
pub const TIME_STEP: f64 = 0.02;
/// The tokens the model may never give (from the model's generation_config.json).
pub const SUPPRESSED: [u32; 88] = [1, 2, 7, 8, 9, 10, 14, 25, 26, 27, 28, 29, 31, 58, 59, 60, 61, 62, 63, 90, 91, 92, 93, 359, 503,
    522, 542, 873, 893, 902, 918, 922, 931, 1350, 1853, 1982, 2460, 2627, 3246, 3253, 3268, 3536, 3846, 3961, 4183, 4667, 6585,
    6647, 7273, 9061, 9383, 10428, 10929, 11938, 12033, 12331, 12562, 13793, 14157, 14635, 15265, 15618, 16553, 16604, 18362,
    18956, 20075, 21675, 22520, 26130, 26161, 26435, 28279, 29464, 31650, 32302, 32470, 36865, 42863, 47425, 49870, 50254,
    50258, 50359, 50360, 50361, 50362, 50363];

/// GPT-2's map from bytes to the characters the vocabulary writes them as: printable ones as themselves, the
/// rest moved up past 255.
fn byte_chars() -> [char; 256] {
    let mut out = ['\0'; 256];
    let printable = |b: u32| (33..=126).contains(&b) || (161..=172).contains(&b) || (174..=255).contains(&b);
    let mut extra = 0;
    for b in 0..256u32 {
        out[b as usize] = if printable(b) { char::from_u32(b).unwrap() } else { extra += 1; char::from_u32(255 + extra).unwrap() };
    }
    out
}

pub struct Tokens {
    /// Each token's piece, by id (empty for ids with none).
    pieces: Vec<String>,
    /// The characters of the pieces back to bytes.
    bytes: HashMap<char, u8>,
    /// Language codes ("en", "de", …) and their tokens.
    pub languages: Vec<(String, u32)>,
}

impl Tokens {
    /// From the texts of `vocab.json` and `added_tokens.json`.
    pub fn load(vocab: &str, added: &str) -> Result<Tokens, String> {
        let read = |text: &str, what: &str| -> Result<HashMap<String, u32>, String> {
            serde_json::from_str(text).map_err(|e| format!("Whisper's {what} can't be read: {e}"))
        };
        let (vocab, added) = (read(vocab, "vocabulary")?, read(added, "special tokens")?);
        let top = vocab.values().chain(added.values()).copied().max().unwrap_or(0) as usize;
        let mut pieces = vec![String::new(); top + 1];
        for (piece, &id) in vocab.iter().chain(added.iter()) { pieces[id as usize] = piece.clone(); }
        let bytes = byte_chars().iter().enumerate().map(|(b, &c)| (c, b as u8)).collect();
        let mut languages: Vec<(String, u32)> = added.iter()
            .filter(|(_, &id)| (FIRST_LANGUAGE..TRANSLATE).contains(&id))
            .filter_map(|(p, &id)| Some((p.strip_prefix("<|")?.strip_suffix("|>")?.to_string(), id)))
            .collect();
        languages.sort_by_key(|l| l.1);
        if pieces.len() <= FIRST_TIME as usize { return Err("Whisper's special tokens are missing.".into()); }
        Ok(Tokens { pieces, bytes, languages })
    }

    /// The text of ordinary tokens (special ones are left out).
    pub fn text(&self, ids: &[u32]) -> String {
        let mut raw = Vec::new();
        for &id in ids.iter().filter(|&&id| id < END) {
            for c in self.pieces.get(id as usize).map_or("", String::as_str).chars() {
                if let Some(&b) = self.bytes.get(&c) { raw.push(b) }
            }
        }
        String::from_utf8_lossy(&raw).into_owned()
    }

    /// The token to give the decoder for a language choice: None (hear which language it is) for "detect" or a code
    /// Whisper doesn't have.
    pub fn choice(&self, code: Option<&str>) -> Option<u32> { code.and_then(|c| self.language(c)) }

    /// A language's token by its code ("en"; "en-US" and "EN" do too).
    pub fn language(&self, code: &str) -> Option<u32> {
        let code = code.split(['-', '_']).next()?.to_ascii_lowercase();
        self.languages.iter().find(|l| l.0 == code).map(|l| l.1)
    }

    pub fn vocabulary_size(&self) -> usize { self.pieces.len() }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A small vocabulary with the real special tokens' ids.
    pub fn small() -> Tokens {
        // Ids Whisper never suppresses (1, 2 and 14 are).
        let vocab = r#"{"Hello": 0, "Ġworld": 11, "!": 12, "Ġcaf": 13, "Ã©": 15, "Ċ": 16}"#;
        let mut added: Vec<String> = vec![format!("\"<|endoftext|>\": {END}"), format!("\"<|startoftranscript|>\": {START}"),
            format!("\"<|en|>\": {FIRST_LANGUAGE}"), format!("\"<|de|>\": {}", FIRST_LANGUAGE + 1),
            format!("\"<|translate|>\": {TRANSLATE}"), format!("\"<|transcribe|>\": {TRANSCRIBE}"),
            format!("\"<|notimestamps|>\": {NO_TIMESTAMPS}")];
        for i in 0..=1500u32 { added.push(format!("\"<|{:.2}|>\": {}", i as f64 * TIME_STEP, FIRST_TIME + i)); }
        Tokens::load(vocab, &format!("{{{}}}", added.join(","))).unwrap()
    }

    #[test]
    fn bytes_are_written_as_gpt2_does() {
        let map = byte_chars();
        assert_eq!(map[b'a' as usize], 'a');
        assert_eq!(map[b' ' as usize], 'Ġ');
        assert_eq!(map[b'\n' as usize], 'Ċ');
        // Every byte has its own character.
        let mut all: Vec<char> = map.to_vec();
        all.sort();
        all.dedup();
        assert_eq!(all.len(), 256);
    }

    #[test]
    fn a_chosen_language_becomes_its_token_and_detect_stays_open() {
        let t = small();
        assert_eq!(t.choice(None), None, "detect automatically: the model hears which language");
        assert_eq!(t.choice(Some("de")), Some(FIRST_LANGUAGE + 1));
        assert_eq!(t.choice(Some("en")), Some(FIRST_LANGUAGE));
        assert_eq!(t.choice(Some("xx")), None, "a language Whisper doesn't have falls back to detecting");
    }

    #[test]
    fn the_language_list_follows_whispers_token_order_and_offers_the_main_ones_first() {
        // Whisper numbers its languages in this order, from the first language token (50259): English, then Chinese…
        let order: Vec<_> = super::super::ALL_LANGUAGES.iter().map(|l| l.0).collect();
        assert_eq!((order[0], order[2], order[12], order[98]), ("en", "de", "nl", "su"));
        assert_eq!(FIRST_LANGUAGE + 98, 50357, "Sundanese is the last language token");
        let shown = super::super::languages();
        assert_eq!(shown.len(), 99);
        assert_eq!(shown.iter().take(5).map(|l| l.0).collect::<Vec<_>>(), ["en", "nl", "de", "fr", "es"]);
        let mut codes: Vec<_> = shown.iter().map(|l| l.0).collect();
        codes.sort();
        codes.dedup();
        assert_eq!(codes.len(), 99);
    }

    #[test]
    fn tokens_become_text_and_special_ones_are_left_out() {
        let t = small();
        assert_eq!(t.text(&[START, FIRST_TIME, 0, 11, 12, FIRST_TIME + 50, END]), "Hello world!");
        // "é" is two bytes, each its own character in the vocabulary.
        assert_eq!(t.text(&[13, 15]), " café");
        assert_eq!(t.language("en-US"), Some(FIRST_LANGUAGE));
        assert_eq!(t.language("DE"), Some(FIRST_LANGUAGE + 1));
        assert_eq!(t.language("xx"), None);
        assert_eq!(t.languages.len(), 2);
        assert!(Tokens::load("{", "{}").is_err());
    }
}
