//! Exporting the soundtrack alone, as the iPad's `AudioExportSettings`: a WAV (24-bit, 48 kHz stereo, written
//! here, the same on every system) or an M4A (AAC, by Windows' encoder). The mix is the export's own
//! (`media::mix`), with the same loudness finish; only the part of the timeline asked for is written.
//!
//! Start one with `ExportJob::start_audio`: progress, cancelling and missing files work as for a video.

// The export dialog's choices: not all of them are on screen yet.
#![allow(dead_code)]

use super::options::AacBitrate;
use super::{ExportJob, Shared};
use crate::media::audio_fx::LoudnessTarget;
use crate::media::mix::{self, FinishedMix, OfflineMix, OpenSound, SoundSource, SAMPLE_RATE};
use editor_core::{Project, Time, TimeRange};
use std::cell::RefCell;
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AudioFormat {
    /// Uncompressed 24-bit, 48 kHz stereo.
    Wav,
    M4a(AacBitrate),
}

impl AudioFormat {
    pub fn extension(self) -> &'static str { match self { AudioFormat::Wav => "wav", AudioFormat::M4a(_) => "m4a" } }

    pub fn title(self) -> String {
        match self { AudioFormat::Wav => "WAV (uncompressed)".into(), AudioFormat::M4a(r) => format!("M4A ({})", r.title()) }
    }

    pub fn bits_per_second(self) -> u64 {
        match self { AudioFormat::Wav => SAMPLE_RATE as u64 * 2 * 24, AudioFormat::M4a(r) => r.kbps() as u64 * 1000 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AudioExportSettings {
    pub format: AudioFormat,
    /// The part of the timeline; None: all of it.
    pub range: Option<TimeRange>,
    /// As `ExportSettings::loudness_target`.
    pub loudness_target: Option<LoudnessTarget>,
}

impl Default for AudioExportSettings {
    fn default() -> Self { AudioExportSettings { format: AudioFormat::M4a(AacBitrate::Kbps192), range: None, loudness_target: None } }
}

impl AudioExportSettings {
    /// The stretch to write, inside the timeline; None when it is empty.
    pub fn resolved_range(&self, project: &Project) -> Option<TimeRange> {
        let total = project.duration();
        let wanted = self.range.unwrap_or(TimeRange::new(Time::ZERO, total));
        let start = wanted.start.max(Time::ZERO).min(total);
        let end = wanted.end().min(total);
        (end > start).then(|| TimeRange::new(start, end - start))
    }

    /// About how many bytes the file takes (plus about 1% for the file's own bookkeeping).
    pub fn estimated_file_size(&self, project: &Project) -> u64 {
        let seconds = self.resolved_range(project).map_or(0.0, |r| r.duration.0 as f64 / Time::PER_SECOND as f64);
        (self.format.bits_per_second() as f64 * seconds / 8.0 * 1.01).round() as u64
    }
}

/// Where the mix goes: 48 kHz stereo, in order.
pub(crate) trait AudioSink {
    fn write(&mut self, stereo: &[f32]) -> Result<(), String>;
    fn finish(self: Box<Self>) -> Result<(), String>;
}

impl ExportJob {
    /// Starts exporting the sound of `project` (its media files in `media_folder`) to `output`, replacing a file
    /// there. M4A needs Windows; WAV is written here, but reading the media files needs Windows too.
    pub fn start_audio(project: Project, media_folder: PathBuf, output: PathBuf, settings: AudioExportSettings) -> ExportJob {
        ExportJob::spawn(output, move |output, shared| run(&project, &media_folder, output, &settings, shared))
    }
}

#[cfg(windows)]
fn run(project: &Project, folder: &Path, output: &Path, settings: &AudioExportSettings, shared: &Shared) -> Result<(), String> {
    use super::driver::Media;
    let mut media = super::windows_media::MfMedia::new()?;
    let sink: Box<dyn AudioSink> = match settings.format {
        AudioFormat::Wav => Box::new(WavWriter::create(output)?),
        AudioFormat::M4a(rate) => Box::new(super::windows_writer::AacFile::create(output, rate)?),
    };
    let mut open = |p: &Path, f: Time| media.sound(p, f);
    render(project, folder, &mut open, settings, sink, shared)
}

#[cfg(not(windows))]
fn run(_: &Project, _: &Path, _: &Path, _: &AudioExportSettings, _: &Shared) -> Result<(), String> {
    Err("Exporting sound needs Windows.".into())
}

type Open<'a> = dyn FnMut(&Path, Time) -> Result<Box<dyn SoundSource>, String> + 'a;

/// Mixes the stretch and hands it to `sink`, a tenth of a second at a time. With a loudness target the mix is
/// measured first (the first half of the progress bar).
pub(crate) fn render(project: &Project, folder: &Path, open: &mut Open<'_>, settings: &AudioExportSettings,
                     mut sink: Box<dyn AudioSink>, shared: &Shared) -> Result<(), String> {
    let range = settings.resolved_range(project).ok_or("There is nothing to export: the timeline is empty.")?;
    let open = RefCell::new(open);
    let opener = || -> Box<OpenSound<'_>> { Box::new(|p: &Path, f: Time| (open.borrow_mut())(p, f)) };
    let cancelled = || shared.is_cancelled();
    let first_share = if settings.loudness_target.is_some() { 0.5 } else { 0.0 };

    enum Mix<'a> { Plain(OfflineMix<'a>), Finished(Box<FinishedMix<'a>>) }
    let mut mix = match settings.loudness_target {
        None => Mix::Plain(OfflineMix::new(project, folder, opener())),
        Some(target) => {
            let report = mix::measure(project, folder, opener(), range, &mut |x| shared.set_progress((x * first_share) as f32), &cancelled)
                .map_err(|e| if cancelled() { super::driver::CANCELLED.to_string() } else { e })?;
            let gain = crate::media::normalising_gain(&report, target).unwrap_or(0.0);
            Mix::Finished(Box::new(FinishedMix::new(OfflineMix::new(project, folder, opener()), gain, LoudnessTarget::TRUE_PEAK_CEILING)))
        }
    };

    let (s0, s1) = (mix::sample_index(range.start), mix::sample_index(range.end()));
    let step = SAMPLE_RATE as i64 / 10;
    let mut block = vec![];
    let mut at = s0;
    while at < s1 {
        if cancelled() { return Err(super::driver::CANCELLED.into()); }
        let end = (at + step).min(s1);
        match &mut mix {
            Mix::Plain(m) => m.render(at, end, &mut block),
            Mix::Finished(m) => m.render(at, end, &mut block),
        }
        sink.write(&block)?;
        at = end;
        shared.set_progress((first_share + (1.0 - first_share) * (at - s0) as f64 / (s1 - s0).max(1) as f64) as f32);
    }
    let missing = match &mix { Mix::Plain(m) => m.missing.clone(), Mix::Finished(m) => m.missing().to_vec() };
    *shared.missing.lock() = missing;
    sink.finish()
}

// MARK: WAV

/// A WAV file of 24-bit, 48 kHz stereo, written as it comes; its sizes are filled in by `finish`. WAV keeps sizes
/// in 32 bits, so a file stops at 4 GB (a little over four hours).
pub(crate) struct WavWriter<W: Write + Seek> {
    out: W,
    data_bytes: u64,
    scratch: Vec<u8>,
}

const WAV_HEADER: usize = 68;
const BYTES_PER_FRAME: u64 = 6;

impl WavWriter<std::io::BufWriter<std::fs::File>> {
    pub(crate) fn create(path: &Path) -> Result<Self, String> {
        let file = std::fs::File::create(path).map_err(|e| format!("Couldn't make the sound file: {e}"))?;
        WavWriter::new(std::io::BufWriter::with_capacity(1 << 20, file))
    }
}

impl<W: Write + Seek> WavWriter<W> {
    pub(crate) fn new(mut out: W) -> Result<Self, String> {
        out.write_all(&wav_header(0)).map_err(write_error)?;
        Ok(WavWriter { out, data_bytes: 0, scratch: vec![] })
    }

    fn into_inner(mut self) -> Result<W, String> {
        let header = wav_header(self.data_bytes);
        let fail = |e: std::io::Error| format!("Couldn't finish the sound file: {e}");
        // RIFF chunks are padded to an even length; 6 bytes a frame always is even.
        self.out.seek(SeekFrom::Start(0)).map_err(fail)?;
        self.out.write_all(&header).map_err(fail)?;
        self.out.seek(SeekFrom::End(0)).map_err(fail)?;
        self.out.flush().map_err(fail)?;
        Ok(self.out)
    }
}

fn write_error(e: std::io::Error) -> String { format!("Couldn't write the sound file: {e}") }

/// The header of a 24-bit stereo 48 kHz WAV holding `data_bytes` of samples. WAVE_FORMAT_EXTENSIBLE, which the
/// format asks for above 16 bits, with the two front speakers.
fn wav_header(data_bytes: u64) -> [u8; WAV_HEADER] {
    let data = data_bytes.min(u32::MAX as u64 - WAV_HEADER as u64) as u32;
    let mut h = Vec::with_capacity(WAV_HEADER);
    h.extend_from_slice(b"RIFF");
    h.extend_from_slice(&(data + WAV_HEADER as u32 - 8).to_le_bytes());
    h.extend_from_slice(b"WAVE");
    h.extend_from_slice(b"fmt ");
    h.extend_from_slice(&40u32.to_le_bytes());
    h.extend_from_slice(&0xFFFEu16.to_le_bytes()); // WAVE_FORMAT_EXTENSIBLE
    h.extend_from_slice(&2u16.to_le_bytes()); // channels
    h.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    h.extend_from_slice(&(SAMPLE_RATE * BYTES_PER_FRAME as u32).to_le_bytes());
    h.extend_from_slice(&(BYTES_PER_FRAME as u16).to_le_bytes()); // block align
    h.extend_from_slice(&24u16.to_le_bytes()); // bits per sample
    h.extend_from_slice(&22u16.to_le_bytes()); // extension size
    h.extend_from_slice(&24u16.to_le_bytes()); // valid bits
    h.extend_from_slice(&3u32.to_le_bytes()); // front left and right
    // KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
    h.extend_from_slice(&[0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71]);
    h.extend_from_slice(b"data");
    h.extend_from_slice(&data.to_le_bytes());
    h.try_into().expect("68 bytes")
}

/// −1…1 to 24-bit, rounded, clipped.
fn to_24_bit(x: f32) -> [u8; 3] {
    let v = if x.is_finite() { (x as f64 * 8_388_607.0).round().clamp(-8_388_608.0, 8_388_607.0) as i32 } else { 0 };
    let b = v.to_le_bytes();
    [b[0], b[1], b[2]]
}

impl<W: Write + Seek> AudioSink for WavWriter<W> {
    fn write(&mut self, stereo: &[f32]) -> Result<(), String> {
        let frames = (stereo.len() / 2) as u64;
        if WAV_HEADER as u64 + self.data_bytes + frames * BYTES_PER_FRAME > u32::MAX as u64 {
            return Err("The sound is too long for a WAV file (at most about four hours). Export a part, or as M4A.".into());
        }
        self.scratch.clear();
        self.scratch.extend(stereo[..frames as usize * 2].iter().flat_map(|&x| to_24_bit(x)));
        self.out.write_all(&self.scratch).map_err(write_error)?;
        self.data_bytes += frames * BYTES_PER_FRAME;
        Ok(())
    }

    fn finish(self: Box<Self>) -> Result<(), String> { self.into_inner().map(|_| ()) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Clip, MediaItem, MediaKind, Track, TrackKind};
    use parking_lot::Mutex;
    use std::io::Cursor;
    use std::sync::Arc;

    /// A WAV in memory, kept when finished.
    struct Memory(Arc<Mutex<Vec<u8>>>, WavWriter<Cursor<Vec<u8>>>);
    impl AudioSink for Memory {
        fn write(&mut self, stereo: &[f32]) -> Result<(), String> { self.1.write(stereo) }
        fn finish(self: Box<Self>) -> Result<(), String> {
            let Memory(out, w) = *self;
            *out.lock() = w.into_inner()?.into_inner();
            Ok(())
        }
    }

    fn memory() -> (Arc<Mutex<Vec<u8>>>, Box<dyn AudioSink>) {
        let out = Arc::new(Mutex::new(vec![]));
        (out.clone(), Box::new(Memory(out, WavWriter::new(Cursor::new(vec![])).unwrap())))
    }

    fn u32_at(b: &[u8], i: usize) -> u32 { u32::from_le_bytes(b[i..i + 4].try_into().unwrap()) }
    fn u16_at(b: &[u8], i: usize) -> u16 { u16::from_le_bytes(b[i..i + 2].try_into().unwrap()) }
    fn sample_at(b: &[u8], i: usize) -> i32 { i32::from_le_bytes([0, b[i], b[i + 1], b[i + 2]]) >> 8 }

    #[test]
    fn a_wav_file_and_its_header() {
        let mut w = WavWriter::new(Cursor::new(vec![])).unwrap();
        w.write(&[0.0, 1.0, -1.0, 0.5, 2.0, f32::NAN]).unwrap();
        // An odd sample left over is dropped (stereo frames only).
        w.write(&[0.25, -0.25, 0.75]).unwrap();
        let b = w.into_inner().unwrap().into_inner();
        assert_eq!(b.len(), WAV_HEADER + 4 * 6);
        assert_eq!(&b[0..4], b"RIFF");
        assert_eq!(u32_at(&b, 4) as usize, b.len() - 8);
        assert_eq!(&b[8..16], b"WAVEfmt ");
        assert_eq!(u32_at(&b, 16), 40);
        assert_eq!(u16_at(&b, 20), 0xFFFE);
        assert_eq!(u16_at(&b, 22), 2);
        assert_eq!(u32_at(&b, 24), 48_000);
        assert_eq!(u32_at(&b, 28), 288_000);
        assert_eq!(u16_at(&b, 32), 6);
        assert_eq!(u16_at(&b, 34), 24);
        assert_eq!(&b[60..64], b"data");
        assert_eq!(u32_at(&b, 64), 24);
        let samples: Vec<i32> = (0..8).map(|i| sample_at(&b, WAV_HEADER + i * 3)).collect();
        assert_eq!(samples, vec![0, 8_388_607, -8_388_607, 4_194_304, 8_388_607, 0, 2_097_152, -2_097_152]);
    }

    #[test]
    fn a_wav_stops_at_four_gigabytes() {
        let mut w = WavWriter::new(Cursor::new(vec![])).unwrap();
        w.data_bytes = u32::MAX as u64 - WAV_HEADER as u64 - 6;
        assert!(w.write(&[0.0, 0.0]).is_ok());
        assert!(w.write(&[0.0, 0.0]).unwrap_err().contains("too long"));
    }

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// One sound clip from 1 s to 3 s of a file holding a steady 0.5.
    fn project() -> Project {
        let mut p = Project::new("Sound");
        p.tracks.clear();
        let item = MediaItem { id: Default::default(), name: "a".into(), kind: MediaKind::Audio, file_name: "a.wav".into(),
            duration: s(100.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        let mut t = Track::new(TrackKind::Audio, "A".into());
        t.clips.push(Clip::new(item.id, s(1.0), s(2.0)));
        p.tracks.push(t);
        p.media.push(item);
        p
    }

    struct Steady { next: i64 }
    impl SoundSource for Steady {
        fn rate(&self) -> u32 { SAMPLE_RATE }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> {
            let first = self.next;
            self.next += 1000;
            Some((first, vec![0.5; 2000]))
        }
    }

    fn steady(_: &Path, from: Time) -> Result<Box<dyn SoundSource>, String> {
        Ok(Box::new(Steady { next: mix::sample_index(from) }))
    }

    #[test]
    fn the_mix_of_a_stretch_goes_to_the_file() {
        let p = project();
        let shared = Shared::default();
        let (out, sink) = memory();
        let settings = AudioExportSettings { format: AudioFormat::Wav, range: Some(TimeRange::new(s(0.5), s(1.0))), loudness_target: None };
        render(&p, Path::new("media"), &mut steady, &settings, sink, &shared).unwrap();
        let b = out.lock().clone();
        // Half a second of silence, then half a second of the clip.
        assert_eq!(u32_at(&b, 64), 48_000 * 6);
        assert_eq!(sample_at(&b, WAV_HEADER), 0);
        let in_clip = sample_at(&b, WAV_HEADER + 30_000 * 6) as f64 / 8_388_607.0;
        assert!((in_clip - 0.5).abs() < 0.01, "{in_clip}");
        assert_eq!(f32::from_bits(shared.progress.load(std::sync::atomic::Ordering::Relaxed)), 1.0);
        assert!(shared.missing.lock().is_empty());
    }

    #[test]
    fn a_loudness_target_turns_it_up_and_a_missing_file_is_named() {
        let p = project();
        let shared = Shared::default();
        let (out, sink) = memory();
        let settings = AudioExportSettings { format: AudioFormat::Wav, range: None, loudness_target: Some(LoudnessTarget::Custom(-6.0)) };
        render(&p, Path::new("media"), &mut steady, &settings, sink, &shared).unwrap();
        let b = out.lock().clone();
        assert_eq!(u32_at(&b, 64), 3 * 48_000 * 6);
        // The meter hardly hears a steady level (it filters out the lowest sounds), so the mix is turned up, as
        // far as the true-peak limiter's −1 dBTP lets it.
        let level = sample_at(&b, WAV_HEADER + 2 * 48_000 * 6) as f64 / 8_388_607.0;
        assert!(level > 0.6 && level <= 0.8913, "{level}");

        let shared = Shared::default();
        let (_, sink) = memory();
        let mut gone = |_: &Path, _: Time| -> Result<Box<dyn SoundSource>, String> { Err("gone".into()) };
        render(&p, Path::new("/nowhere"), &mut gone, &AudioExportSettings { format: AudioFormat::Wav, ..Default::default() }, sink, &shared).unwrap();
        assert_eq!(*shared.missing.lock(), vec!["a.wav".to_string()]);
    }

    #[test]
    fn an_empty_stretch_or_a_cancel_stops_it() {
        let p = project();
        let shared = Shared::default();
        let empty = AudioExportSettings { range: Some(TimeRange::new(s(5.0), s(1.0))), ..Default::default() };
        assert!(empty.resolved_range(&p).is_none());
        assert!(render(&p, Path::new("m"), &mut steady, &empty, memory().1, &shared).unwrap_err().contains("nothing to export"));
        shared.cancel.store(true, std::sync::atomic::Ordering::SeqCst);
        let err = render(&p, Path::new("m"), &mut steady, &AudioExportSettings::default(), memory().1, &shared).unwrap_err();
        assert_eq!(err, super::super::driver::CANCELLED);
    }

    #[test]
    fn ranges_and_sizes() {
        let p = project();
        let all = AudioExportSettings { format: AudioFormat::Wav, ..Default::default() };
        assert_eq!(all.resolved_range(&p), Some(TimeRange::new(Time::ZERO, s(3.0))));
        let past = AudioExportSettings { range: Some(TimeRange::new(s(2.0), s(10.0))), ..all };
        assert_eq!(past.resolved_range(&p), Some(TimeRange::new(s(2.0), s(1.0))));
        assert_eq!(all.estimated_file_size(&p), (288_000.0 * 3.0 * 1.01_f64).round() as u64);
        let m4a = AudioExportSettings { format: AudioFormat::M4a(AacBitrate::Kbps128), ..all };
        assert_eq!(m4a.format.extension(), "m4a");
        assert_eq!(m4a.estimated_file_size(&p), (16_000.0 * 3.0 * 1.01_f64).round() as u64);
        assert_eq!(m4a.format.title(), "M4A (AAC 128 kbps)");
    }

    #[cfg(not(windows))]
    #[test]
    fn elsewhere_it_says_it_needs_windows() {
        let dir = std::env::temp_dir().join(format!("audio-export-test-{}", std::process::id()));
        let job = ExportJob::start_audio(project(), dir.clone(), dir.join("out.wav"), AudioExportSettings::default());
        while job.is_done().is_none() { std::thread::sleep(std::time::Duration::from_millis(5)); }
        assert!(job.is_done().unwrap().unwrap_err().contains("Windows"));
    }
}
