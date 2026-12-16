//! Soft subtitles and chapters in a finished MP4 or MOV file: text tracks ("tx3g", 3GPP timed text) added to the
//! file after the encoder has written it, as AVFoundation's writer does on the iPad. The Windows encoder writes
//! the picture and sound; this adds to the file's boxes without touching what is there:
//! - a subtitle track (`sbtl`), enabled, that players list and can turn on and off;
//! - a chapter track (`text`) that the picture track points at (`tref/chap`), as QuickTime and Apple's players read.
//!
//! The new samples go in a new `mdat` box at the end of the file, the new `trak` boxes in `moov`, and when `moov`
//! comes before the media data (a "fast start" file) the old chunk offsets are moved by how much `moov` grew.

use editor_core::subtitles::timed_text::{self, Sample};
use editor_core::time::Time;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

/// What kind of text track.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextKind { Subtitles, Chapters }

/// One text track to add: its samples cover the whole file end to end (`timed_text::samples`), times from 0.
#[derive(Clone, Debug)]
pub struct TextTrack {
    pub kind: TextKind,
    /// The track's name in players' menus.
    pub name: String,
    /// ISO 639-2 language ("eng", "und" when not known).
    pub language: String,
    pub samples: Vec<Sample>,
}

fn be16(v: u16) -> [u8; 2] { v.to_be_bytes() }
fn be32(v: u32) -> [u8; 4] { v.to_be_bytes() }

fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut out = be32(8 + body.len() as u32).to_vec();
    out.extend_from_slice(kind);
    out.extend_from_slice(body);
    out
}

fn full(kind: &[u8; 4], flags: u32, body: &[u8]) -> Vec<u8> {
    let mut b = be32(flags).to_vec();   // version 0 and the flags
    b.extend_from_slice(body);
    bx(kind, &b)
}

/// 'und' and other three-letter languages as the 15 bits `mdhd` keeps.
fn language_code(code: &str) -> u16 {
    let mut b = code.bytes().filter(u8::is_ascii_lowercase);
    let (a, c, d) = (b.next().unwrap_or(b'u'), b.next().unwrap_or(b'n'), b.next().unwrap_or(b'd'));
    (((a - 0x60) as u16 & 0x1F) << 10) | (((c - 0x60) as u16 & 0x1F) << 5) | ((d - 0x60) as u16 & 0x1F)
}

/// Milliseconds a sample lasts, with the rounding carried so the track's total stays right.
fn durations_ms(samples: &[Sample]) -> Vec<u32> {
    let mut out = vec![];
    let mut carried_end = 0i64;
    for s in samples {
        let end = (s.range.end().0 as f64 / Time::PER_SECOND as f64 * 1000.0).round() as i64;
        out.push((end - carried_end).max(0) as u32);
        carried_end = end.max(carried_end);
    }
    out
}

struct Made { trak: Vec<u8>, data: Vec<u8> }

/// The `trak` for one text track. `data_offset` is where its samples start in the file; `movie_scale` the movie's
/// time scale; `picture` the picture's size for the text box.
fn make_trak(track: &TextTrack, id: u32, movie_scale: u32, picture: (u32, u32), data_offset: u32) -> Made {
    let mut data = vec![];
    let mut sizes = vec![];
    for s in &track.samples {
        let d = timed_text::sample_data(&s.text);
        sizes.push(d.len() as u32);
        data.extend(d);
    }
    let ms = durations_ms(&track.samples);
    let total_ms: u64 = ms.iter().map(|&m| m as u64).sum();
    let movie_duration = (total_ms * movie_scale as u64 / 1000) as u32;
    let subtitles = track.kind == TextKind::Subtitles;

    let mut tkhd = vec![];
    tkhd.extend(be32(0)); tkhd.extend(be32(0));                    // creation, modification
    tkhd.extend(be32(id)); tkhd.extend(be32(0));                   // track id, reserved
    tkhd.extend(be32(movie_duration));
    tkhd.extend([0u8; 8]);                                         // reserved
    tkhd.extend(be16(0)); tkhd.extend(be16(0)); tkhd.extend(be16(0)); tkhd.extend(be16(0));   // layer, group, volume, reserved
    for v in [0x10000u32, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { tkhd.extend(be32(v)); }   // unity matrix
    let (w, h) = if subtitles { picture } else { (0, 0) };
    tkhd.extend(be32(w << 16)); tkhd.extend(be32(h << 16));
    let tkhd = full(b"tkhd", if subtitles { 0x7 } else { 0x2 }, &tkhd);

    let mut mdhd = vec![];
    mdhd.extend(be32(0)); mdhd.extend(be32(0)); mdhd.extend(be32(1000)); mdhd.extend(be32(total_ms as u32));
    mdhd.extend(be16(language_code(&track.language))); mdhd.extend(be16(0));
    let mdhd = full(b"mdhd", 0, &mdhd);

    let mut hdlr = vec![];
    hdlr.extend(be32(0));
    hdlr.extend_from_slice(if subtitles { b"sbtl" } else { b"text" });
    hdlr.extend([0u8; 12]);
    hdlr.extend_from_slice(track.name.as_bytes());
    hdlr.push(0);
    let hdlr = full(b"hdlr", 0, &hdlr);

    let nmhd = full(b"nmhd", 0, &[]);
    let url = full(b"url ", 1, &[]);
    let mut dref = be32(1).to_vec();
    dref.extend(url);
    let dinf = bx(b"dinf", &full(b"dref", 0, &dref));

    let mut stsd = be32(1).to_vec();
    stsd.extend(timed_text::sample_description(picture.0 as i64, picture.1 as i64, None));
    let stsd = full(b"stsd", 0, &stsd);
    let mut stts = be32(ms.len() as u32).to_vec();
    for m in &ms { stts.extend(be32(1)); stts.extend(be32(*m)); }
    let stts = full(b"stts", 0, &stts);
    let mut stsc = be32(1).to_vec();
    stsc.extend(be32(1)); stsc.extend(be32(sizes.len() as u32)); stsc.extend(be32(1));
    let stsc = full(b"stsc", 0, &stsc);
    let mut stsz = be32(0).to_vec();
    stsz.extend(be32(sizes.len() as u32));
    for s in &sizes { stsz.extend(be32(*s)); }
    let stsz = full(b"stsz", 0, &stsz);
    let mut stco = be32(1).to_vec();
    stco.extend(be32(data_offset));
    let stco = full(b"stco", 0, &stco);

    let stbl = bx(b"stbl", &[stsd, stts, stsc, stsz, stco].concat());
    let minf = bx(b"minf", &[nmhd, dinf, stbl].concat());
    let mdia = bx(b"mdia", &[mdhd, hdlr, minf].concat());
    Made { trak: bx(b"trak", &[tkhd, mdia].concat()), data }
}

/// One box found in a byte range: its type, where it starts, where its body starts and where it ends.
#[derive(Clone, Copy, Debug)]
struct Found { kind: [u8; 4], start: usize, body: usize, end: usize }

fn children(data: &[u8], from: usize, to: usize) -> Vec<Found> {
    let mut out = vec![];
    let mut at = from;
    while at + 8 <= to {
        let size32 = u32::from_be_bytes(data[at..at + 4].try_into().unwrap_or([0; 4])) as usize;
        let kind: [u8; 4] = data[at + 4..at + 8].try_into().unwrap_or([0; 4]);
        let (header, size) = match size32 {
            1 if at + 16 <= to => (16, u64::from_be_bytes(data[at + 8..at + 16].try_into().unwrap_or([0; 8])) as usize),
            0 => (8, to - at),
            n => (8, n),
        };
        if size < header || at + size > to { break; }
        out.push(Found { kind, start: at, body: at + header, end: at + size });
        at += size;
    }
    out
}

/// Moves every chunk offset of the tracks in `moov` (bytes of a moov box) that points at or after `from` by `delta`.
fn shift_offsets(moov: &mut [u8], from: u64, delta: i64) -> Result<(), String> {
    fn walk(data: &mut [u8], start: usize, end: usize, from: u64, delta: i64) -> Result<(), String> {
        let found = children(data, start, end);
        for f in found {
            match &f.kind {
                b"trak" | b"mdia" | b"minf" | b"stbl" => walk(data, f.body, f.end, from, delta)?,
                b"stco" => {
                    let count = u32::from_be_bytes(data[f.body + 4..f.body + 8].try_into().unwrap_or([0; 4])) as usize;
                    for i in 0..count {
                        let p = f.body + 8 + i * 4;
                        if p + 4 > f.end { break; }
                        let v = u32::from_be_bytes(data[p..p + 4].try_into().unwrap_or([0; 4])) as u64;
                        if v >= from {
                            let moved = v as i64 + delta;
                            if !(0..=u32::MAX as i64).contains(&moved) { return Err("the file is too big for 32-bit chunk offsets".into()); }
                            data[p..p + 4].copy_from_slice(&(moved as u32).to_be_bytes());
                        }
                    }
                }
                b"co64" => {
                    let count = u32::from_be_bytes(data[f.body + 4..f.body + 8].try_into().unwrap_or([0; 4])) as usize;
                    for i in 0..count {
                        let p = f.body + 8 + i * 8;
                        if p + 8 > f.end { break; }
                        let v = u64::from_be_bytes(data[p..p + 8].try_into().unwrap_or([0; 8]));
                        if v >= from { data[p..p + 8].copy_from_slice(&((v as i64 + delta) as u64).to_be_bytes()); }
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }
    let len = moov.len();
    walk(moov, 8, len, from, delta)
}

/// The moov box with the new tracks in it: next track id raised, a chapter reference on the picture track, and the
/// new `trak` boxes at the end. `new` are the trak boxes (their size doesn't depend on their chunk offsets).
fn grow_moov(moov: &[u8], new: &[Vec<u8>], chapter_track: Option<u32>, next_id: u32) -> Result<Vec<u8>, String> {
    let kids = children(moov, 8, moov.len());
    let mut body = vec![];
    let mut done_reference = chapter_track.is_none();
    for k in &kids {
        let mut piece = moov[k.start..k.end].to_vec();
        match &k.kind {
            b"mvhd" => {
                // Whatever the version, the box ends with the next track id.
                let at = piece.len() - 4;
                let current = u32::from_be_bytes(piece[at..].try_into().unwrap_or([0; 4]));
                piece[at..].copy_from_slice(&current.max(next_id).to_be_bytes());
            }
            b"trak" if !done_reference && is_picture_track(moov, k) => {
                let tref = bx(b"tref", &bx(b"chap", &be32(chapter_track.unwrap_or(0))));
                let size = piece.len() + tref.len();
                piece[0..4].copy_from_slice(&be32(size as u32));
                piece.extend(tref);
                done_reference = true;
            }
            _ => {}
        }
        body.extend(piece);
    }
    if !done_reference { return Err("the file has no picture track to hang the chapters on".into()); }
    for t in new { body.extend_from_slice(t); }
    Ok(bx(b"moov", &body))
}

fn is_picture_track(moov: &[u8], trak: &Found) -> bool {
    for m in children(moov, trak.body, trak.end).into_iter().filter(|c| &c.kind == b"mdia") {
        for h in children(moov, m.body, m.end).into_iter().filter(|c| &c.kind == b"hdlr") {
            if moov.get(h.body + 8..h.body + 12) == Some(b"vide") { return true; }
        }
    }
    false
}

/// The ids of the tracks and the movie's time scale, from the old moov.
fn movie_facts(moov: &[u8]) -> Result<(u32, u32, Option<(u32, u32)>), String> {
    let mut scale = 1000;
    let mut highest = 0u32;
    let mut picture = None;
    for k in children(moov, 8, moov.len()) {
        match &k.kind {
            b"mvhd" => {
                let version = moov[k.body];
                let at = k.body + 4 + if version == 1 { 16 } else { 8 };
                scale = u32::from_be_bytes(moov[at..at + 4].try_into().map_err(|_| "a damaged movie header")?).max(1);
            }
            b"trak" => {
                for c in children(moov, k.body, k.end) {
                    if &c.kind == b"tkhd" {
                        let version = moov[c.body];
                        let at = c.body + 4 + if version == 1 { 16 } else { 8 };
                        highest = highest.max(u32::from_be_bytes(moov[at..at + 4].try_into().map_err(|_| "a damaged track header")?));
                        if is_picture_track(moov, &k) {
                            let end = c.end;
                            let w = u32::from_be_bytes(moov[end - 8..end - 4].try_into().unwrap_or([0; 4])) >> 16;
                            let h = u32::from_be_bytes(moov[end - 4..end].try_into().unwrap_or([0; 4])) >> 16;
                            picture = Some((w, h));
                        }
                    }
                }
            }
            _ => {}
        }
    }
    Ok((scale, highest, picture))
}

/// Adds the text tracks to the file at `path`, in place (through a copy that replaces it when done). The
/// picture and sound are not rewritten. Without tracks it does nothing.
pub fn add_text_tracks(path: &Path, tracks: &[TextTrack]) -> Result<(), String> {
    let tracks: Vec<&TextTrack> = tracks.iter().filter(|t| !t.samples.is_empty()).collect();
    if tracks.is_empty() { return Ok(()); }
    let mut file = std::fs::File::open(path).map_err(|e| format!("couldn't open the video: {e}"))?;
    let length = file.metadata().map_err(|e| e.to_string())?.len();

    // The top-level boxes (headers only).
    let mut tops: Vec<(Found, u64)> = vec![];
    let mut at = 0u64;
    while at + 8 <= length {
        file.seek(SeekFrom::Start(at)).map_err(|e| e.to_string())?;
        let mut head = [0u8; 16];
        let n = file.read(&mut head).map_err(|e| e.to_string())?;
        if n < 8 { break; }
        let size32 = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as u64;
        let kind = [head[4], head[5], head[6], head[7]];
        let (header, size) = match size32 { 1 if n >= 16 => (16, u64::from_be_bytes(head[8..16].try_into().unwrap_or([0; 8]))), 0 => (8, length - at), s => (8, s) };
        if size < header || at + size > length { return Err("the video file's boxes are damaged".into()); }
        tops.push((Found { kind, start: 0, body: 0, end: 0 }, at));
        tops.last_mut().map(|t| { t.0.start = at as usize; t.0.end = (at + size) as usize; t.0.body = (at + header) as usize; });
        at += size;
    }
    let moov = tops.iter().find(|t| &t.0.kind == b"moov").ok_or("the video file has no movie box")?.0;
    let first_mdat = tops.iter().find(|t| &t.0.kind == b"mdat").map(|t| t.0.start as u64);
    if moov.body - moov.start != 8 { return Err("the video file's movie box has a 64-bit size, which isn't handled".into()); }
    let (m_start, m_end) = (moov.start as u64, moov.end as u64);
    let mut old_moov = vec![0u8; (m_end - m_start) as usize];
    file.seek(SeekFrom::Start(m_start)).map_err(|e| e.to_string())?;
    file.read_exact(&mut old_moov).map_err(|e| e.to_string())?;

    let (scale, highest, picture) = movie_facts(&old_moov)?;
    let picture = picture.unwrap_or((1920, 1080));
    let ids: Vec<u32> = (0..tracks.len() as u32).map(|i| highest + 1 + i).collect();
    let chapter_id = tracks.iter().zip(&ids).find(|(t, _)| t.kind == TextKind::Chapters).map(|(_, id)| *id);

    // Build once with a placeholder offset to learn how much moov grows, then again with the real offsets.
    let build = |offsets: &[u32]| -> Vec<Made> { tracks.iter().zip(&ids).zip(offsets).map(|((t, id), o)| make_trak(t, *id, scale, picture, *o)).collect() };
    let probe = build(&vec![0; tracks.len()]);
    let new_traks: Vec<Vec<u8>> = probe.iter().map(|m| m.trak.clone()).collect();
    let grown = grow_moov(&old_moov, &new_traks, chapter_id, highest + tracks.len() as u32 + 1)?;
    let delta = grown.len() as i64 - old_moov.len() as i64;
    let new_length = length as i64 + delta;
    let mut offsets = vec![];
    let mut cursor = new_length as u64 + 8;   // after the new mdat's header
    for m in &probe { offsets.push(u32::try_from(cursor).map_err(|_| "the file is too big for 32-bit chunk offsets")?); cursor += m.data.len() as u64; }
    let made = build(&offsets);
    let new_traks: Vec<Vec<u8>> = made.iter().map(|m| m.trak.clone()).collect();
    let mut new_moov = grow_moov(&old_moov, &new_traks, chapter_id, highest + tracks.len() as u32 + 1)?;
    // A moov in front of the media data moves it: the old tracks' offsets follow (the new ones are already right).
    if first_mdat.is_some_and(|m| m > m_start) && delta != 0 {
        let old_kids_end = new_moov.len() - new_traks.iter().map(Vec::len).sum::<usize>();
        let mut head = new_moov[..old_kids_end].to_vec();
        shift_offsets(&mut head, m_end, delta)?;
        head.extend(new_traks.iter().flatten());
        new_moov = head;
    }

    // Write the new file next to the old one, then put it in its place.
    let temp = path.with_extension("tmp-text");
    let result = (|| -> Result<(), String> {
        let mut out = std::io::BufWriter::new(std::fs::File::create(&temp).map_err(|e| e.to_string())?);
        let mut copy = |from: u64, to: u64, out: &mut dyn Write| -> Result<(), String> {
            file.seek(SeekFrom::Start(from)).map_err(|e| e.to_string())?;
            std::io::copy(&mut (&mut file).take(to - from), out).map(|_| ()).map_err(|e| e.to_string())
        };
        copy(0, m_start, &mut out)?;
        out.write_all(&new_moov).map_err(|e| e.to_string())?;
        copy(m_end, length, &mut out)?;
        let data: Vec<u8> = made.iter().flat_map(|m| m.data.iter().copied()).collect();
        out.write_all(&be32(8 + data.len() as u32)).map_err(|e| e.to_string())?;
        out.write_all(b"mdat").map_err(|e| e.to_string())?;
        out.write_all(&data).map_err(|e| e.to_string())?;
        out.flush().map_err(|e| e.to_string())
    })();
    drop(file);
    match result {
        Ok(()) => std::fs::rename(&temp, path).map_err(|e| { let _ = std::fs::remove_file(&temp); e.to_string() }),
        Err(e) => { let _ = std::fs::remove_file(&temp); Err(e) }
    }
}

/// What to put in a file: the part of the timeline exported (None: all of it) and which tracks are asked for.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Embed { pub range: Option<editor_core::TimeRange>, pub subtitles: bool, pub chapters: bool }

/// Subtitle and chapter tracks for `project`'s export of a range, as asked: none when neither is asked for or
/// there is nothing to write.
pub fn tracks_for(project: &editor_core::Project, what: Embed) -> Vec<TextTrack> {
    use editor_core::export_settings::ExportRange;
    use editor_core::TimeRange;
    let Some(window) = what.range.map_or(ExportRange::Whole, ExportRange::Range).resolve(project) else { return vec![] };
    let mut out = vec![];
    if what.subtitles {
        // Cues from the file's start, as the picture is; from the top captions track.
        let cues: Vec<(String, TimeRange)> = project.subtitle_cues_in(None, false, window, Time::ZERO - window.start, &Default::default())
            .into_iter().map(|c| (c.text, c.range)).collect();
        let samples = timed_text::samples(&cues, TimeRange::new(Time::ZERO, window.duration));
        if samples.iter().any(|s| !s.text.is_empty()) {
            out.push(TextTrack { kind: TextKind::Subtitles, name: "Subtitles".into(), language: "und".into(), samples });
        }
    }
    if what.chapters {
        let samples: Vec<Sample> = project.chapter_samples(window).into_iter()
            .map(|s| Sample { text: s.text, range: TimeRange::new(s.range.start - window.start, s.range.duration) }).collect();
        if !samples.is_empty() {
            out.push(TextTrack { kind: TextKind::Chapters, name: "Chapters".into(), language: "und".into(), samples });
        }
    }
    out
}

/// After an export: puts the asked-for text tracks in the finished file. Only MP4 and MOV files take them.
pub fn embed(project: &editor_core::Project, output: &Path, what: Embed) -> Result<(), String> {
    if !(what.subtitles || what.chapters) { return Ok(()); }
    let ext = output.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    if !matches!(ext.as_str(), "mp4" | "mov" | "m4v") { return Ok(()); }
    add_text_tracks(output, &tracks_for(project, what))
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::TimeRange;

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// A small MP4: one picture track whose one chunk of bytes is `payload`; moov before or after the media data.
    fn video_file(moov_first: bool, payload: &[u8]) -> Vec<u8> {
        let ftyp = bx(b"ftyp", b"isom\0\0\0\0isom");
        let make_moov = |chunk_at: u32| {
            let mut mvhd = vec![];
            for v in [0u32, 0, 1000, 10_000, 0x10000] { mvhd.extend(be32(v)); }
            mvhd.extend(be16(0x0100)); mvhd.extend([0u8; 10]);
            for v in [0x10000u32, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { mvhd.extend(be32(v)); }
            mvhd.extend([0u8; 24]);
            mvhd.extend(be32(2));
            let mut tkhd = vec![];
            tkhd.extend(be32(0)); tkhd.extend(be32(0)); tkhd.extend(be32(1)); tkhd.extend(be32(0)); tkhd.extend(be32(10_000));
            tkhd.extend([0u8; 8]); tkhd.extend([0u8; 8]);
            for v in [0x10000u32, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { tkhd.extend(be32(v)); }
            tkhd.extend(be32(1920 << 16)); tkhd.extend(be32(1080 << 16));
            let mut hdlr = be32(0).to_vec();
            hdlr.extend_from_slice(b"vide"); hdlr.extend([0u8; 12]); hdlr.push(0);
            let mut stsd = be32(0).to_vec();
            stsd.extend(be32(0));
            let mut stsz = be32(0).to_vec(); stsz.extend(be32(1)); stsz.extend(be32(payload.len() as u32));
            let mut stco = be32(1).to_vec(); stco.extend(be32(chunk_at));
            let stbl = bx(b"stbl", &[full(b"stsd", 0, &stsd), full(b"stsz", 0, &stsz), full(b"stco", 0, &stco)].concat());
            let mdia = bx(b"mdia", &[full(b"hdlr", 0, &hdlr), bx(b"minf", &stbl)].concat());
            let trak = bx(b"trak", &[full(b"tkhd", 7, &tkhd), mdia].concat());
            bx(b"moov", &[full(b"mvhd", 0, &mvhd), trak].concat())
        };
        let mdat = bx(b"mdat", payload);
        if moov_first {
            let size = make_moov(0).len();
            let at = (ftyp.len() + size + 8) as u32;
            [ftyp, make_moov(at), mdat].concat()
        } else {
            let at = (ftyp.len() + 8) as u32;
            [ftyp.clone(), mdat, make_moov(at)].concat()
        }
    }

    /// What a player would read: each text track's handler, and its samples as text with their start and length in ms.
    fn read_text_tracks(data: &[u8]) -> Vec<(String, Vec<(String, u64, u64)>)> {
        let top = children(data, 0, data.len());
        let moov = top.iter().find(|b| &b.kind == b"moov").unwrap();
        let mut out = vec![];
        for trak in children(data, moov.body, moov.end).into_iter().filter(|b| &b.kind == b"trak") {
            let mdia = children(data, trak.body, trak.end).into_iter().find(|b| &b.kind == b"mdia").unwrap();
            let hdlr = children(data, mdia.body, mdia.end).into_iter().find(|b| &b.kind == b"hdlr").unwrap();
            let kind = String::from_utf8_lossy(&data[hdlr.body + 8..hdlr.body + 12]).into_owned();
            if kind == "vide" { continue; }
            let minf = children(data, mdia.body, mdia.end).into_iter().find(|b| &b.kind == b"minf").unwrap();
            let stbl = children(data, minf.body, minf.end).into_iter().find(|b| &b.kind == b"stbl").unwrap();
            let find = |k: &[u8; 4]| children(data, stbl.body, stbl.end).into_iter().find(|b| &b.kind == k).unwrap();
            let u32_at = |p: usize| u32::from_be_bytes(data[p..p + 4].try_into().unwrap());
            let (stts, stsz, stco) = (find(b"stts"), find(b"stsz"), find(b"stco"));
            let count = u32_at(stsz.body + 8) as usize;
            let mut at = u32_at(stco.body + 8) as usize;
            let mut time = 0u64;
            let mut samples = vec![];
            for i in 0..count {
                let size = u32_at(stsz.body + 12 + i * 4) as usize;
                let ms = u32_at(stts.body + 8 + i * 8 + 4) as u64;
                let len = u16::from_be_bytes(data[at..at + 2].try_into().unwrap()) as usize;
                samples.push((String::from_utf8(data[at + 2..at + 2 + len].to_vec()).unwrap(), time, ms));
                at += size;
                time += ms;
            }
            out.push((kind, samples));
        }
        out
    }

    fn cues() -> Vec<(String, TimeRange)> {
        vec![("Hello there".into(), TimeRange::new(s(1.0), s(2.0))), ("Second\nline".into(), TimeRange::new(s(4.0), s(2.5)))]
    }

    fn written(moov_first: bool) -> (Vec<u8>, Vec<u8>) {
        let payload: Vec<u8> = (0..200u8).collect();
        let dir = std::env::temp_dir().join(format!("destinova-mp4text-{}", editor_core::Id::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("out.mp4");
        std::fs::write(&file, video_file(moov_first, &payload)).unwrap();
        let window = TimeRange::new(Time::ZERO, s(10.0));
        let tracks = vec![
            TextTrack { kind: TextKind::Subtitles, name: "Subtitles".into(), language: "eng".into(), samples: timed_text::samples(&cues(), window) },
            TextTrack { kind: TextKind::Chapters, name: "Chapters".into(), language: "und".into(),
                        samples: timed_text::samples(&[("Intro".into(), TimeRange::new(s(0.0), s(4.0))), ("Part two".into(), TimeRange::new(s(4.0), s(6.0)))], window) },
        ];
        add_text_tracks(&file, &tracks).unwrap();
        let data = std::fs::read(&file).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        (data, payload)
    }

    fn check(moov_first: bool) {
        let (data, payload) = written(moov_first);
        let tracks = read_text_tracks(&data);
        assert_eq!(tracks.len(), 2, "{tracks:?}");
        // The subtitle track: gaps are empty samples, cues are timed in whole milliseconds.
        let (kind, samples) = &tracks[0];
        assert_eq!(kind, "sbtl");
        let shown: Vec<(&str, u64, u64)> = samples.iter().filter(|x| !x.0.is_empty()).map(|x| (x.0.as_str(), x.1, x.2)).collect();
        assert_eq!(shown, vec![("Hello there", 1000, 2000), ("Second\nline", 4000, 2500)]);
        assert_eq!(samples.iter().map(|x| x.2).sum::<u64>(), 10_000);
        // The chapter track.
        let (kind, chapters) = &tracks[1];
        assert_eq!(kind, "text");
        assert_eq!(chapters.iter().map(|c| (c.0.as_str(), c.1, c.2)).collect::<Vec<_>>(), vec![("Intro", 0, 4000), ("Part two", 4000, 6000)]);
        // The picture track still finds its bytes, and points at the chapters.
        let top = children(&data, 0, data.len());
        let moov = top.iter().find(|b| &b.kind == b"moov").unwrap();
        let video = children(&data, moov.body, moov.end).into_iter().find(|b| &b.kind == b"trak").unwrap();
        let mdia = children(&data, video.body, video.end).into_iter().find(|b| &b.kind == b"mdia").unwrap();
        let minf = children(&data, mdia.body, mdia.end).into_iter().find(|b| &b.kind == b"minf").unwrap();
        let stbl = children(&data, minf.body, minf.end).into_iter().find(|b| &b.kind == b"stbl").unwrap();
        let stco = children(&data, stbl.body, stbl.end).into_iter().find(|b| &b.kind == b"stco").unwrap();
        let at = u32::from_be_bytes(data[stco.body + 8..stco.body + 12].try_into().unwrap()) as usize;
        assert_eq!(&data[at..at + payload.len()], &payload[..], "moov_first {moov_first}");
        let tref = children(&data, video.body, video.end).into_iter().find(|b| &b.kind == b"tref").expect("a chapter reference");
        let chap = children(&data, tref.body, tref.end).into_iter().find(|b| &b.kind == b"chap").unwrap();
        let referenced = u32::from_be_bytes(data[chap.body..chap.body + 4].try_into().unwrap());
        assert_eq!(referenced, 3, "the chapter track's id (picture 1, subtitles 2, chapters 3)");
        // The movie's next track id moved past the new tracks.
        let mvhd = children(&data, moov.body, moov.end).into_iter().find(|b| &b.kind == b"mvhd").unwrap();
        assert_eq!(u32::from_be_bytes(data[mvhd.end - 4..mvhd.end].try_into().unwrap()), 4);
    }

    #[test]
    fn cues_and_chapters_read_back_from_a_file_with_moov_at_the_end() { check(false); }

    #[test]
    fn cues_and_chapters_read_back_and_the_picture_still_plays_with_moov_first() { check(true); }

    #[test]
    fn a_project_gives_its_captions_and_marker_chapters_timed_from_the_range_start() {
        let mut p = crate::store::demo_project().unwrap();
        p.markers.clear();
        let heard = vec![crate::analysis::captions::TimedCaption::new("Hello", TimeRange::new(s(3.0), s(1.5)))];
        crate::analysis::captions::add_captions(&mut p, &heard, &Default::default()).unwrap();
        p.add_marker(s(2.0), "Start", editor_core::MarkerColor::Blue);
        p.add_marker(s(3.5), "Middle", editor_core::MarkerColor::Blue);
        let all = tracks_for(&p, Embed { range: None, subtitles: true, chapters: true });
        assert_eq!(all.iter().map(|t| t.kind).collect::<Vec<_>>(), vec![TextKind::Subtitles, TextKind::Chapters]);
        let shown: Vec<(&str, Time)> = all[0].samples.iter().filter(|x| !x.text.is_empty()).map(|x| (x.text.as_str(), x.range.start)).collect();
        assert_eq!(shown, vec![("Hello", s(3.0))]);
        let names: Vec<&str> = all[1].samples.iter().map(|x| x.text.as_str()).collect();
        assert_eq!(names, vec!["Intro", "Start", "Middle"]);
        // Only from 2 s: everything is timed from there.
        let part = tracks_for(&p, Embed { range: Some(TimeRange::new(s(2.0), s(4.0))), subtitles: true, chapters: true });
        let shown: Vec<Time> = part[0].samples.iter().filter(|x| !x.text.is_empty()).map(|x| x.range.start).collect();
        assert_eq!(shown, vec![s(1.0)]);
        assert_eq!(part[1].samples[0].range.start, Time::ZERO);
        // Neither asked for: nothing.
        assert!(tracks_for(&p, Embed { range: None, subtitles: false, chapters: false }).is_empty());
    }

    #[test]
    fn nothing_to_add_leaves_the_file_alone_and_a_broken_file_is_refused() {
        let dir = std::env::temp_dir().join(format!("destinova-mp4text-{}", editor_core::Id::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("a.mp4");
        std::fs::write(&file, video_file(false, b"abc")).unwrap();
        let before = std::fs::read(&file).unwrap();
        add_text_tracks(&file, &[]).unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), before);
        std::fs::write(&file, b"not a video").unwrap();
        let t = TextTrack { kind: TextKind::Subtitles, name: "S".into(), language: "und".into(), samples: timed_text::samples(&cues(), TimeRange::new(Time::ZERO, s(10.0))) };
        assert!(add_text_tracks(&file, &[t]).is_err());
        assert_eq!(std::fs::read(&file).unwrap(), b"not a video");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
