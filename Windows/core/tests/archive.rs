//! The same checks as Core/Tests/EditorCoreTests/ArchiveTests.swift (and the SHA-256 answers of RenderCacheTests).

use editor_core::archive::zip::{path_is_safe, CHUNK, METHOD_DEFLATE, METHOD_STORE};
use editor_core::archive::*;
use editor_core::*;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

fn s(seconds: f64) -> Time { Time::seconds(seconds) }

struct Folder(PathBuf);
impl Folder {
    fn new() -> Folder {
        let p = std::env::temp_dir().join(format!("ArchiveTests-{}", Id::new()));
        std::fs::create_dir_all(&p).unwrap();
        Folder(p)
    }
    fn file(&self, name: &str) -> PathBuf { self.0.join(name) }
}
impl Drop for Folder {
    fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
}

/// Stands in for real deflate: run-length coding (count, byte), reversible and smaller for repeated bytes, which is
/// all the method and checksum tests need.
struct StubCodec;
impl ZipDeflateCodec for StubCodec {
    fn deflate(&self, data: &[u8]) -> Result<Vec<u8>, String> {
        let mut out = vec![];
        let mut i = 0;
        while i < data.len() {
            let b = data[i];
            let mut n = 1;
            while i + n < data.len() && data[i + n] == b && n < 255 { n += 1; }
            out.push(n as u8);
            out.push(b);
            i += n;
        }
        Ok(out)
    }
    fn inflate(&self, data: &[u8], _: usize) -> Result<Vec<u8>, String> {
        Ok(data.chunks_exact(2).flat_map(|p| std::iter::repeat_n(p[1], p[0] as usize)).collect())
    }
}

#[test]
fn sha256_known_answers() {
    use editor_core::sha256::hex;
    assert_eq!(hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
               "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
    // Over one block, with the length spilling into a second.
    assert_eq!(hex(&[0x61; 1000]), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3");
}

#[test]
fn crc32_known_values() {
    assert_eq!(Crc32::checksum(b"123456789"), 0xCBF4_3926);
    assert_eq!(Crc32::checksum(b""), 0);
    // In pieces, of lengths that aren't multiples of eight, the same as at once.
    let bytes: Vec<u8> = (0..1000u32).map(|i| (i.wrapping_mul(31).wrapping_add(7)) as u8).collect();
    let mut c = Crc32::new();
    c.update(&bytes[..13]);
    c.update(&bytes[13..513]);
    c.update(&bytes[513..]);
    assert_eq!(c.value, Crc32::checksum(&bytes));
}

fn round_trip(zip64: bool) {
    let folder = Folder::new();
    let source = folder.file("big.bin");
    // Over one chunk, so the file is streamed in several pieces.
    let bytes: Vec<u8> = (0..CHUNK + 12_345).map(|i| (i.wrapping_mul(7)) as u8).collect();
    std::fs::write(&source, &bytes).unwrap();
    let url = folder.file(if zip64 { "test64.zip" } else { "test.zip" });
    let mut writer = ZipWriter::create(&url, Some(Box::new(StubCodec))).unwrap();
    writer.force_zip64 = zip64;
    let json = format!("{}{}", "{}".repeat(10), " ".repeat(600)).into_bytes();
    writer.add_data("manifest.json", &json, true, None).unwrap();
    writer.add_file("Media/clip ünïcode.mov", &source, None).unwrap();
    writer.add_directory("LUTs", None).unwrap();
    writer.add_data("empty.txt", b"", true, None).unwrap();
    writer.finish().unwrap();

    let reader = ZipReader::open(&url, Some(Box::new(StubCodec))).unwrap();
    let paths: Vec<&str> = reader.entries.iter().map(|e| e.path.as_str()).collect();
    assert_eq!(paths, ["manifest.json", "Media/clip ünïcode.mov", "LUTs/", "empty.txt"]);
    assert_eq!(reader.data(reader.entry("manifest.json").unwrap()).unwrap(), json);
    // Deflated on disk (the stub made it smaller), the same bytes back.
    assert_eq!(reader.entry("manifest.json").unwrap().method, METHOD_DEFLATE);
    assert_eq!(reader.data(reader.entry("empty.txt").unwrap()).unwrap(), Vec::<u8>::new());
    assert!(reader.entry("LUTs/").unwrap().is_directory());
    let out = folder.file("out/big.bin");
    let mut progressed = 0u64;
    let mut note = |n: u64| progressed = n;
    reader.extract(reader.entry("Media/clip ünïcode.mov").unwrap(), &out, Some(&mut note)).unwrap();
    assert_eq!(std::fs::read(&out).unwrap(), bytes);
    assert_eq!(progressed, bytes.len() as u64);
}

#[test]
fn zip_round_trip() { round_trip(false); }

#[test]
fn zip64_round_trip() { round_trip(true); }

#[test]
fn zip_without_codec_stores_and_needs_codec_to_inflate() {
    let folder = Folder::new();
    let url = folder.file("plain.zip");
    let mut writer = ZipWriter::create(&url, None).unwrap();
    let text = "x".repeat(500).into_bytes();
    writer.add_data("a.txt", &text, true, None).unwrap();
    writer.finish().unwrap();
    let reader = ZipReader::open(&url, None).unwrap();
    assert_eq!(reader.entries[0].method, METHOD_STORE);
    assert_eq!(reader.data(&reader.entries[0]).unwrap(), text);

    let packed = folder.file("packed.zip");
    let mut w2 = ZipWriter::create(&packed, Some(Box::new(StubCodec))).unwrap();
    w2.add_data("a.txt", &text, true, None).unwrap();
    w2.finish().unwrap();
    let r2 = ZipReader::open(&packed, None).unwrap();
    assert_eq!(r2.data(&r2.entries[0]), Err(ZipError::NeedsCodec("a.txt".into())));
}

#[test]
fn zip_finds_damage() {
    let folder = Folder::new();
    let url = folder.file("bad.zip");
    let mut writer = ZipWriter::create(&url, None).unwrap();
    writer.add_data("a.txt", b"hello there, this is a test", true, None).unwrap();
    writer.finish().unwrap();
    let mut bytes = std::fs::read(&url).unwrap();
    // Flip a byte of the stored data (after the 30-byte header and the 5-byte name).
    bytes[36] ^= 0xFF;
    std::fs::write(&url, bytes).unwrap();
    let reader = ZipReader::open(&url, None).unwrap();
    assert_eq!(reader.data(&reader.entries[0]), Err(ZipError::ChecksumMismatch("a.txt".into())));
    let not_zip = folder.file("not.zip");
    std::fs::write(&not_zip, "just text, not a zip at all").unwrap();
    assert_eq!(ZipReader::open(&not_zip, None).err(), Some(ZipError::NotAZip));
}

#[test]
fn zip_refuses_unsafe_and_duplicate_names() {
    for bad in ["../x", "/etc/passwd", "a/../../b", "a\\b", "", "C:/x", "a//b"] {
        assert!(!path_is_safe(bad), "{bad}");
    }
    assert!(path_is_safe("Media/a b.mov"));
    assert!(path_is_safe("LUTs/"));
    let folder = Folder::new();
    let mut writer = ZipWriter::create(&folder.file("dupe.zip"), None).unwrap();
    writer.add_data("a", b"", true, None).unwrap();
    assert_eq!(writer.add_data("a", b"", true, None), Err(ZipError::DuplicateEntry("a".into())));
    assert!(writer.add_data("../a", b"", true, None).is_err());
}

// MARK: Archive

#[allow(clippy::too_many_arguments)]
fn item(name: &str, kind: &str, file_name: &str, duration: Time, width: i64, height: i64, fps30: bool, has_audio: bool) -> MediaItem {
    let mut v = json!({"id": Id::new(), "name": name, "kind": kind, "fileName": file_name, "duration": duration,
        "width": width, "height": height, "hasAudio": has_audio});
    if fps30 { v["frameRate"] = json!({"numerator": 30, "denominator": 1}); }
    serde_json::from_value(v).unwrap()
}

fn clip(media: Id, start: f64, duration: f64, source_start: f64) -> Clip {
    let mut c = Clip::new(media, s(start), s(duration));
    c.source_start = s(source_start);
    c
}

struct Sample { p: Project, video: Id, sound: Id, unused: Id, picture: Id }

fn sample_project() -> Sample {
    let mut p = Project::new("Trip");
    let video = item("Beach", "video", "v.mov", s(60.0), 1920, 1080, true, true);
    let sound = item("Song", "audio", "s.m4a", s(100.0), 0, 0, false, false);
    let unused = item("Spare", "video", "u.mov", s(10.0), 0, 0, true, false);
    let picture = item("Logo", "image", "p.png", Time::ZERO, 100, 100, false, false);
    let ids = (video.id, sound.id, unused.id, picture.id);
    p.media = vec![video, sound, unused, picture];
    let a = clip(ids.0, 0.0, 5.0, 10.0);
    let b = clip(ids.0, 5.0, 5.0, 30.0);
    let c = clip(ids.3, 10.0, 2.0, 0.0);
    let mut stab = a.clone();
    stab.stabilization = Some(json!({"analysisID": Id::new(), "clipID": a.id,
        "sourceRange": {"start": s(10.0), "duration": s(5.0)}}));
    let snd = clip(ids.1, 0.0, 20.0, 0.0);
    p.tracks[0].clips = vec![stab, b, c];
    p.tracks[1].clips = vec![snd];
    p.source_marks = vec![
        SourceMarks { media_id: ids.0, in_point: Some(s(12.0)), out_point: Some(s(50.0)) },
        SourceMarks { media_id: ids.2, in_point: Some(s(1.0)), out_point: None },
    ];
    Sample { p, video: ids.0, sound: ids.1, unused: ids.2, picture: ids.3 }
}

fn range(start: f64, end: f64) -> TimeRange { TimeRange::new(s(start), s(end) - s(start)) }

#[test]
fn used_ranges_cover_every_clip_with_handles() {
    let x = sample_project();
    let ranges = x.p.used_media_ranges(s(1.0));
    // 10…15 and 30…35, one stretch covering both, a second either side.
    assert_eq!(ranges.get(&x.video), Some(&range(9.0, 36.0)));
    // From the file's start: the handle can't go before it.
    assert_eq!(ranges.get(&x.sound), Some(&range(0.0, 21.0)));
    assert_eq!(ranges.get(&x.unused), None);
    assert_eq!(ranges.get(&x.picture), None);
    // A handle that reaches past both ends: the whole file, so nothing to trim.
    assert_eq!(x.p.used_media_ranges(s(200.0)).get(&x.video), None);
}

#[test]
fn used_ranges_include_nested_sequences_and_freeze_frames() {
    let mut x = sample_project();
    let mut frozen = clip(x.unused, 0.0, 3.0, 4.0);
    frozen.freeze = true;
    let mut track = Track::new(TrackKind::Video, "V".into());
    track.clips = vec![frozen];
    x.p.nested = vec![NestedSequence { id: Id::new(), name: "Inner".into(), tracks: vec![track], multicam: None }];
    let ranges = x.p.used_media_ranges(Time::ZERO);
    assert_eq!(ranges[&x.unused].start, s(4.0));
    assert_eq!(ranges[&x.unused].duration, FrameRate::FPS30.frame());
    assert!(x.p.media_used_anywhere().contains(&x.unused));
    assert!(ranges.contains_key(&x.video));
}

#[test]
fn trimming_keeps_the_same_frames_on_screen() {
    let x = sample_project();
    let ranges = x.p.used_media_ranges(s(1.0));
    let trims: HashMap<Id, MediaTrim> =
        ranges.iter().map(|(id, r)| (*id, MediaTrim { range: *r, file_name: format!("t-{}.mov", Id::new()) })).collect();
    let t = x.p.trimming_media(&trims);
    assert!(t.media_item(x.unused).is_none(), "unused media is left out");
    assert_eq!(t.source_marks.iter().map(|m| m.media_id).collect::<Vec<_>>(), [x.video]);
    assert_eq!(t.media_item(x.picture).unwrap().file_name, "p.png");
    let v = t.media_item(x.video).unwrap();
    assert_eq!(v.duration, s(27.0));
    assert_eq!(v.file_name, trims[&x.video].file_name);
    assert_eq!(t.media_item(x.sound).unwrap().duration, s(21.0));
    // Each clip shows the same moment of the original: new source time + offset = old source time.
    let old: Vec<&Clip> = x.p.tracks.iter().flat_map(|t| &t.clips).collect();
    let new: Vec<&Clip> = t.tracks.iter().flat_map(|t| &t.clips).collect();
    for (o, n) in old.iter().zip(new) {
        let offset = ranges.get(&o.media_id).map(|r| r.start).unwrap_or(Time::ZERO);
        assert_eq!(n.source_start + offset, o.source_start);
        assert!(n.source_start >= Time::ZERO);
        if let Some(item) = t.media_item(n.media_id).filter(|i| i.duration > Time::ZERO) {
            assert!(n.source_range().end() <= item.duration);
        }
    }
    assert_eq!(t.tracks[0].clips[0].stabilization.as_ref().unwrap()["sourceRange"]["start"], json!(s(1.0)));
    assert_eq!(t.source_marks[0].in_point, Some(s(3.0)));
    // The out mark was past the kept part: held at its end.
    assert_eq!(t.source_marks[0].out_point, Some(s(27.0)));
    assert_eq!(t.problems(), Vec::<String>::new());
}

#[test]
fn trimming_moves_subclips_with_their_media() {
    let mut x = sample_project();
    let (keep, gone, cut) = (Id::new(), Id::new(), Id::new());
    x.p.extra.insert("panel".into(), json!({"subclips": [
        {"id": keep, "mediaID": x.video, "name": "Wave", "range": {"start": s(12.0), "duration": s(4.0)}},
        {"id": gone, "mediaID": x.video, "name": "Late", "range": {"start": s(50.0), "duration": s(4.0)}},
        {"id": cut, "mediaID": x.unused, "name": "Spare", "range": {"start": 0, "duration": s(1.0)}},
    ], "entries": [{"id": gone, "rating": 3}, {"id": keep, "rating": 5}]}));
    let ranges = x.p.used_media_ranges(s(1.0));
    let trims: HashMap<Id, MediaTrim> = ranges.iter().map(|(id, r)| (*id, MediaTrim { range: *r, file_name: "t.mov".into() })).collect();
    let t = x.p.trimming_media(&trims);
    let subs = t.extra["panel"]["subclips"].as_array().unwrap();
    assert_eq!(subs.len(), 1);
    assert_eq!(subs[0]["id"], json!(keep));
    assert_eq!(subs[0]["range"], json!({"start": s(3.0), "duration": s(4.0)}));
    assert_eq!(t.extra["panel"]["entries"], json!([{"id": keep, "rating": 5}]));
}

#[test]
fn manifest_round_trip_and_checks() {
    let x = sample_project();
    let manifest = ArchiveManifest::new(1_800_000_000.0, "Test", &x.p, ArchiveMediaMode::Trimmed, s(1.0), vec![ArchivedMedia {
        media_id: x.video, file_name: "x.mov".into(), original_file_name: "v.mov".into(), source_offset: s(9.0),
        duration: s(27.0), byte_count: 1234 }]);
    let data = manifest.encoded();
    assert_eq!(ArchiveManifest::decode(&data), Ok(manifest.clone()));
    assert_eq!(manifest.total_media_bytes(), 1234);
    // Plain JSON another app can read: ISO dates, flicks as whole numbers.
    let text = String::from_utf8(data).unwrap();
    assert!(text.contains("\"kind\" : \"destinova.project-archive\""));
    assert!(text.contains("2027-01-15T08:00:00Z"));

    assert_eq!(ArchiveManifest::decode(br#"{"format":1,"kind":"other"}"#), Err(ManifestError::NotAnArchive));
    assert_eq!(ArchiveManifest::decode(br#"{"format":99,"kind":"destinova.project-archive"}"#), Err(ManifestError::NewerFormat(99)));
}

#[test]
fn what_an_archive_includes() {
    assert!(includes("thumbnail.jpg"));
    assert!(includes("LUTs/index.json"));
    assert!(includes("Transcripts/abc.json"));
    assert!(includes("Analysis/abc.motion"));
    for no in ["summary.json", "removed-media.json", "Waveforms/a.wave", "Cache/Reversed/a.mov", "Versions/index.json",
               "LUTs/.DS_Store", "Media/a.mov", "../LUTs/a"] {
        assert!(!includes(no), "{no}");
    }
    assert_eq!(file_name("Trip: day 1/2"), "Trip day 1 2.destinova");
    assert_eq!(file_name("  "), "Project.destinova");
}

#[test]
fn import_gives_a_new_id_and_unlinks_missing_files() {
    let x = sample_project();
    let new_id = Id::new();
    let present: HashSet<String> = ["v.mov".to_string(), "p.png".to_string()].into();
    let (imported, unlinked) = prepare_import(&x.p, new_id, &present);
    assert_eq!(imported.id, new_id);
    assert_eq!(imported.name, x.p.name);
    let ids: HashSet<Id> = unlinked.iter().map(|m| m.id).collect();
    assert_eq!(ids, HashSet::from([x.sound, x.unused]));
    assert_eq!(imported.media_item(x.sound).unwrap().file_name, "");
    assert_eq!(imported.media_item(x.video).unwrap().file_name, "v.mov");
    assert_eq!(imported.media_item(x.picture).unwrap().file_name, "p.png");
    assert_eq!(imported.unlinked_media().iter().map(|m| m.id).collect::<HashSet<_>>(), ids);
}

// MARK: Versions

fn version(kind: VersionKind, name: &str, at: f64, fingerprint: &str) -> ProjectVersion {
    ProjectVersion::new(name, kind, at, &Project::new("P"), 10, fingerprint)
}
fn v(kind: VersionKind, at: f64) -> ProjectVersion { version(kind, "v", at, "f") }

#[test]
fn versions_are_pruned_oldest_first_and_named_ones_kept() {
    let mut index = VersionIndex::default();
    let named = version(VersionKind::Manual, "Rough cut", 0.0, "f");
    index.add(named.clone(), VersionIndex::AUTOMATIC_LIMIT, None, 0.0);
    let mut pruned = vec![];
    for i in 1..=60 {
        let kind = if i % 7 == 0 { VersionKind::BeforeOperation } else { VersionKind::Automatic };
        pruned.extend(index.add(v(kind, (i * 60) as f64), VersionIndex::AUTOMATIC_LIMIT, None, 0.0));
    }
    assert_eq!(index.versions().len(), 51);
    assert_eq!(pruned.len(), 10);
    assert!(index.versions().contains(&named), "a named version is never pruned");
    // The ten oldest went.
    let mut times: Vec<f64> = pruned.iter().map(|v| v.created).collect();
    times.sort_by(f64::total_cmp);
    assert_eq!(times, (1..=10).map(|i| (i * 60) as f64).collect::<Vec<_>>());
    // Newest first.
    assert_eq!(index.versions()[0].created, 3600.0);
    assert_eq!(index.versions().last(), Some(&named));

    // By age: older than half an hour goes, even under the limit.
    let gone = index.prune(50, Some(1800.0), 3600.0);
    assert!(gone.iter().all(|v| v.created < 1800.0));
    assert!(index.versions().contains(&named));
    assert_eq!(index.versions().iter().filter(|v| !v.is_pinned()).count(), 31);
}

#[test]
fn version_added_out_of_order_keeps_date_order() {
    let mut index = VersionIndex::default();
    for at in [100.0, 300.0, 200.0] { index.add(v(VersionKind::Automatic, at), 50, None, 0.0); }
    assert_eq!(index.versions().iter().map(|v| v.created).collect::<Vec<_>>(), [300.0, 200.0, 100.0]);
}

#[test]
fn version_names() {
    let mut index = VersionIndex::default();
    assert_eq!(index.manual_name("  "), "Version 1");
    let name = index.manual_name("Rough cut");
    index.add(version(VersionKind::Manual, &name, 1.0, "f"), 50, None, 0.0);
    assert_eq!(index.manual_name(" Rough cut "), "Rough cut 2");
    let name = index.manual_name("Rough cut");
    index.add(version(VersionKind::Manual, &name, 2.0, "f"), 50, None, 0.0);
    assert_eq!(index.manual_name("Rough cut"), "Rough cut 3");
    assert_eq!(index.manual_name(""), "Version 3");
    index.add(version(VersionKind::Manual, "Version 3", 3.0, "f"), 50, None, 0.0);
    assert_eq!(index.manual_name(""), "Version 4");
    assert_eq!(VersionIndex::before_name("Nest"), "Before Nest");
    assert_eq!(VersionIndex::before_name(" "), "Before a change");

    let auto = version(VersionKind::Automatic, VersionIndex::AUTOMATIC_NAME, 4.0, "f");
    index.add(auto.clone(), 50, None, 0.0);
    assert!(index.rename(auto.id, "Rough cut"));
    assert_eq!(index.version(auto.id).unwrap().name, "Rough cut 3");
    assert_eq!(index.version(auto.id).unwrap().kind, VersionKind::Manual);
    assert!(!index.rename(auto.id, "   "));
}

#[test]
fn automatic_version_timing() {
    let mut index = VersionIndex::default();
    let t0 = 10_000.0;
    assert!(index.automatic_is_due(t0, VersionIndex::AUTOMATIC_INTERVAL));
    index.add(version(VersionKind::Automatic, "v", t0, "abc"), 50, None, 0.0);
    assert!(!index.automatic_is_due(t0 + 60.0, VersionIndex::AUTOMATIC_INTERVAL));
    assert!(index.automatic_is_due(t0 + VersionIndex::AUTOMATIC_INTERVAL, VersionIndex::AUTOMATIC_INTERVAL));
    assert!(index.is_unchanged("abc"));
    assert!(!index.is_unchanged("abd"));
    assert_eq!(VersionIndex::fingerprint(b""), "cbf29ce484222325");
    assert_ne!(VersionIndex::fingerprint(b"a"), VersionIndex::fingerprint(b"b"));
}

#[test]
fn version_index_file_round_trip() {
    let mut index = VersionIndex::default();
    index.add(version(VersionKind::Manual, "A", 1_800_000_000.0, "f"), 50, None, 0.0);
    index.add(version(VersionKind::BeforeOperation, "Before Nest", 1_800_000_100.0, "f"), 50, None, 0.0);
    let back = VersionIndex::decode(&index.encoded()).unwrap();
    assert_eq!(back, index);
    assert_eq!(VersionIndex::decode(br#"{"format":9,"versions":[]}"#), Err(VersionIndexError::NewerFormat(9)));
}

#[test]
fn version_index_reads_the_ipads_file() {
    // As Swift's JSONEncoder writes it (sorted keys, ISO dates).
    let text = r#"{"format":1,"versions":[{"byteCount":10,"clipCount":0,"created":"2027-01-15T08:00:00Z","duration":0,
        "fingerprint":"f","id":"6C61796F-7574-4D61-736B-000000000001","kind":"beforeOperation","name":"Before Nest",
        "projectName":"P"}]}"#;
    let index = VersionIndex::decode(text.as_bytes()).unwrap();
    assert_eq!(index.versions()[0].created, 1_800_000_000.0);
    assert_eq!(index.versions()[0].kind, VersionKind::BeforeOperation);
    assert_eq!(index.versions()[0].file_name(), "6C61796F-7574-4D61-736B-000000000001.json");
}

#[test]
fn file_health_and_newest_readable_version() {
    let p = Project::new("Good");
    let good = p.encode().into_bytes();
    assert_eq!(ProjectFileHealth::check(Some(&good)), ProjectFileHealth::Good);
    assert_eq!(ProjectFileHealth::check(None), ProjectFileHealth::Missing);
    assert_eq!(ProjectFileHealth::check(Some(b"")), ProjectFileHealth::Damaged);
    assert_eq!(ProjectFileHealth::check(Some(&good[..good.len() / 2])), ProjectFileHealth::Damaged);
    let mut newer: serde_json::Value = serde_json::from_slice(&good).unwrap();
    newer["format"] = json!(99);
    assert_eq!(ProjectFileHealth::check(Some(&serde_json::to_vec(&newer).unwrap())), ProjectFileHealth::NewerFormat(99));
    assert!(!ProjectFileHealth::NewerFormat(99).needs_recovery());
    assert!(ProjectFileHealth::Damaged.needs_recovery());

    let mut index = VersionIndex::default();
    let (broken, fine, older) = (v(VersionKind::Automatic, 300.0), v(VersionKind::Automatic, 200.0), v(VersionKind::Manual, 100.0));
    for x in [&broken, &fine, &older] { index.add(x.clone(), 50, None, 0.0); }
    let files: HashMap<Id, Vec<u8>> = [(broken.id, b"{".to_vec()), (fine.id, good.clone()), (older.id, good.clone())].into();
    let (version, project) = index.newest_readable(|v| files.get(&v.id).cloned()).unwrap();
    assert_eq!(version, fine);
    assert_eq!(project, p);
    assert!(VersionIndex::default().newest_readable(|_| Some(good.clone())).is_none());
}
