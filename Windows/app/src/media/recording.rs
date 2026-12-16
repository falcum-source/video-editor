//! Recording a voice-over from the microphone into the project's Media folder, as the iPad does
//! (App/Sources/Engine/VoiceOver.swift): one file at a time, named after the media item it becomes
//! (`<id>.wav`), with a level meter. Recordings shorter than 0.3 s are thrown away.
//!
//! The sound card side (WASAPI capture, media/windows/capture.rs) only hands samples to a `CaptureSink`; writing
//! the file, the meter and the bookkeeping are here, where they are tested on every machine.

use editor_core::{Id, Time};
use parking_lot::Mutex;
use std::fmt;
use std::fs::File;
use std::io::{BufWriter, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;

/// Shorter recordings are a slip of the finger: deleted, not placed.
pub const MIN_SECONDS: f64 = 0.3;

/// Why recording couldn't start (or stopped).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RecordError {
    /// No microphone is connected or turned on.
    NoMicrophone,
    /// Windows' privacy settings don't let apps use the microphone.
    PermissionDenied,
    /// Already recording.
    Busy,
    /// Anything else, in words.
    Failed(String),
}

impl fmt::Display for RecordError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RecordError::NoMicrophone => f.write_str("No microphone was found. Connect one, or turn it on in Windows' sound settings."),
            RecordError::PermissionDenied => f.write_str(
                "Windows doesn't let this app use the microphone. Turn on \"Let desktop apps access your microphone\" in Settings, Privacy & security, Microphone.",
            ),
            RecordError::Busy => f.write_str("Already recording."),
            RecordError::Failed(why) => write!(f, "Couldn't record: {why}"),
        }
    }
}

impl std::error::Error for RecordError {}

// ---------------------------------------------------------------------------------------------------------------
// WAV files
// ---------------------------------------------------------------------------------------------------------------

/// The 44-byte header of a 16-bit PCM WAV file holding `data_bytes` of sound.
pub fn wav_header(rate: u32, channels: u16, data_bytes: u32) -> [u8; 44] {
    let block = channels as u32 * 2;
    let mut h = [0u8; 44];
    h[0..4].copy_from_slice(b"RIFF");
    h[4..8].copy_from_slice(&data_bytes.saturating_add(36).to_le_bytes());
    h[8..12].copy_from_slice(b"WAVE");
    h[12..16].copy_from_slice(b"fmt ");
    h[16..20].copy_from_slice(&16u32.to_le_bytes());
    h[20..22].copy_from_slice(&1u16.to_le_bytes()); // PCM
    h[22..24].copy_from_slice(&channels.to_le_bytes());
    h[24..28].copy_from_slice(&rate.to_le_bytes());
    h[28..32].copy_from_slice(&(rate * block).to_le_bytes());
    h[32..34].copy_from_slice(&(block as u16).to_le_bytes());
    h[34..36].copy_from_slice(&16u16.to_le_bytes());
    h[36..40].copy_from_slice(b"data");
    h[40..44].copy_from_slice(&data_bytes.to_le_bytes());
    h
}

/// Writes a 16-bit PCM WAV file as samples arrive. The header's lengths are brought up to date every second, so
/// a recording cut short by a crash still opens.
pub struct WavWriter {
    out: BufWriter<File>,
    rate: u32,
    channels: u16,
    data_bytes: u64,
    since_header: u64,
}

/// WAV can't hold more than 4 GB: past that the rest is dropped (about 12 hours of mono at 48 kHz).
const WAV_LIMIT: u64 = u32::MAX as u64 - 64;

impl WavWriter {
    pub fn create(path: &Path, rate: u32, channels: u16) -> std::io::Result<WavWriter> {
        let mut out = BufWriter::new(File::create(path)?);
        out.write_all(&wav_header(rate, channels, 0))?;
        out.flush()?;
        Ok(WavWriter { out, rate, channels: channels.max(1), data_bytes: 0, since_header: 0 })
    }

    /// Interleaved samples −1…1 (`channels` per frame).
    pub fn write(&mut self, samples: &[f32]) -> std::io::Result<()> {
        let room = ((WAV_LIMIT - self.data_bytes) / 2) as usize;
        let mut bytes = Vec::with_capacity(samples.len().min(room) * 2);
        for &s in samples.iter().take(room) {
            let s = if s.is_finite() { s.clamp(-1.0, 1.0) } else { 0.0 };
            bytes.extend_from_slice(&((s * 32767.0).round() as i16).to_le_bytes());
        }
        self.out.write_all(&bytes)?;
        self.data_bytes += bytes.len() as u64;
        self.since_header += bytes.len() as u64;
        if self.since_header >= self.rate as u64 * self.channels as u64 * 2 {
            self.since_header = 0;
            self.update_header()?;
        }
        Ok(())
    }

    pub fn frames(&self) -> u64 { self.data_bytes / (2 * self.channels as u64) }

    fn update_header(&mut self) -> std::io::Result<()> {
        self.out.flush()?;
        let file = self.out.get_mut();
        file.seek(SeekFrom::Start(0))?;
        file.write_all(&wav_header(self.rate, self.channels, self.data_bytes as u32))?;
        file.seek(SeekFrom::End(0))?;
        Ok(())
    }

    /// Writes the final header and closes the file.
    pub fn finish(mut self) -> std::io::Result<()> {
        self.update_header()?;
        self.out.get_ref().sync_all()
    }
}

// ---------------------------------------------------------------------------------------------------------------
// From the microphone to the file
// ---------------------------------------------------------------------------------------------------------------

/// What the capture thread hands the sound to. It writes mono (the channels averaged), keeps the meter and
/// notes a failure; it never blocks for long.
pub struct CaptureSink {
    path: PathBuf,
    writer: Mutex<Option<WavWriter>>,
    rate: AtomicU32,
    frames: AtomicU64,
    /// Sum of squares and count since the meter was last read.
    meter: Mutex<(f64, u64)>,
    last_level: AtomicU32,
    failed: Mutex<Option<String>>,
    ended: AtomicBool,
    scratch: Mutex<Vec<f32>>,
}

impl CaptureSink {
    pub fn new(path: PathBuf) -> CaptureSink {
        CaptureSink {
            path,
            writer: Mutex::new(None),
            rate: AtomicU32::new(0),
            frames: AtomicU64::new(0),
            meter: Mutex::new((0.0, 0)),
            last_level: AtomicU32::new(0),
            failed: Mutex::new(None),
            ended: AtomicBool::new(false),
            scratch: Mutex::new(Vec::new()),
        }
    }

    /// The microphone is open at this rate: the file is made.
    pub fn begin(&self, rate: u32) -> Result<(), RecordError> {
        if let Some(dir) = self.path.parent() { std::fs::create_dir_all(dir).map_err(|e| RecordError::Failed(e.to_string()))?; }
        let w = WavWriter::create(&self.path, rate, 1).map_err(|e| RecordError::Failed(e.to_string()))?;
        *self.writer.lock() = Some(w);
        self.rate.store(rate, Ordering::Release);
        Ok(())
    }

    /// Interleaved samples from the microphone.
    pub fn push(&self, samples: &[f32], channels: usize) {
        let ch = channels.max(1);
        let mut mono = self.scratch.lock();
        mono.clear();
        mono.extend(samples.chunks_exact(ch).map(|f| f.iter().sum::<f32>() / ch as f32));
        self.take(&mono);
    }

    /// The microphone reported `frames` of silence (Windows' "silent" flag).
    pub fn silence(&self, frames: usize) {
        let mut mono = self.scratch.lock();
        mono.clear();
        mono.resize(frames, 0.0);
        self.take(&mono);
    }

    fn take(&self, mono: &[f32]) {
        {
            let mut m = self.meter.lock();
            m.0 += mono.iter().map(|&s| (s as f64) * (s as f64)).sum::<f64>();
            m.1 += mono.len() as u64;
        }
        let mut w = self.writer.lock();
        if let Some(writer) = w.as_mut() {
            match writer.write(mono) {
                Ok(()) => self.frames.store(writer.frames(), Ordering::Release),
                Err(e) => {
                    *w = None;
                    self.fail(format!("the file couldn't be written ({e})"));
                }
            }
        }
    }

    /// Recording stopped by itself (the microphone was unplugged, the disk is full): what was recorded is kept.
    pub fn fail(&self, why: String) {
        self.failed.lock().get_or_insert(why);
        self.ended.store(true, Ordering::Release);
    }

    pub fn elapsed(&self) -> Time {
        let rate = self.rate.load(Ordering::Acquire);
        if rate == 0 { return Time::ZERO; }
        Time::seconds(self.frames.load(Ordering::Acquire) as f64 / rate as f64)
    }

    /// The iPad's meter: the average power since the last reading, (dB + 50) / 50, 0…1.
    pub fn level(&self) -> f32 {
        let (sum, n) = std::mem::take(&mut *self.meter.lock());
        if n == 0 { return f32::from_bits(self.last_level.load(Ordering::Relaxed)); }
        let level = meter_level((sum / n as f64).sqrt());
        self.last_level.store(level.to_bits(), Ordering::Relaxed);
        level
    }

    fn close(&self) -> std::io::Result<()> {
        match self.writer.lock().take() {
            Some(w) => w.finish(),
            None => Ok(()),
        }
    }
}

/// (dB + 50) / 50 of a linear RMS, 0…1: −50 dBFS and below is empty, 0 dBFS full.
pub fn meter_level(rms: f64) -> f32 {
    if rms <= 0.0 { return 0.0; }
    ((20.0 * rms.log10() + 50.0) / 50.0).clamp(0.0, 1.0) as f32
}

/// The running capture: stop it by setting `quit` and joining the thread.
pub struct CaptureThread {
    pub quit: Arc<AtomicBool>,
    pub thread: Option<JoinHandle<()>>,
}

impl CaptureThread {
    fn stop(mut self) {
        self.quit.store(true, Ordering::Release);
        if let Some(t) = self.thread.take() { let _ = t.join(); }
    }
}

/// A microphone this PC has: Windows' id for it and its name ("Microphone (USB Audio Device)").
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Microphone {
    pub id: String,
    pub name: String,
}

/// The microphone voice-overs are recorded from; None: Windows' default.
static CHOSEN: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

/// Records from this microphone from the next recording on (None: Windows' default).
pub fn set_microphone(id: Option<String>) {
    if let Ok(mut c) = CHOSEN.lock() { *c = id; }
}

/// The microphone chosen, if any.
pub fn chosen_microphone() -> Option<String> { CHOSEN.lock().ok().and_then(|c| c.clone()) }

/// The PC's microphones that are plugged in and on (none elsewhere than Windows).
pub fn microphones() -> Vec<Microphone> { super::imp::microphones() }

/// The PC's speakers and headphones that are plugged in and on (named like microphones: an id and a name).
pub fn output_devices() -> Vec<Microphone> { super::imp::output_devices() }

/// Opens the microphone and starts handing its sound to the sink; returns once it is recording (or couldn't).
pub type StartCapture = dyn Fn(Arc<CaptureSink>) -> Result<CaptureThread, RecordError> + Send + Sync;

/// A finished recording, ready to be placed: its file is `<id>.wav` in the media folder.
#[derive(Clone, Debug, PartialEq)]
pub struct Recording {
    pub id: Id,
    pub path: PathBuf,
    pub file_name: String,
    pub duration: Time,
}

struct Running {
    id: Id,
    sink: Arc<CaptureSink>,
    capture: CaptureThread,
}

/// Records voice-overs. Used from the screen's thread: `start`, then read `level` and `elapsed` about 20 times a
/// second while `is_recording`, then `stop` (or `cancel`). If `stopped_by_itself` turns true, call `stop` as if
/// the user had: what was recorded is kept.
pub struct VoiceRecorder {
    start_capture: Arc<StartCapture>,
    running: Option<Running>,
}

impl VoiceRecorder {
    /// Records from the default microphone (WASAPI). Elsewhere than Windows `start` gives an error.
    pub fn new() -> VoiceRecorder { Self::with_capture(Arc::new(super::imp::start_capture)) }

    pub fn with_capture(start_capture: Arc<StartCapture>) -> VoiceRecorder { VoiceRecorder { start_capture, running: None } }

    /// Starts recording a new file in `media_folder`. Gives the media item id the recording will have.
    pub fn start(&mut self, media_folder: &Path) -> Result<Id, RecordError> {
        if self.running.is_some() { return Err(RecordError::Busy); }
        let id = Id::new();
        let path = media_folder.join(format!("{id}.wav"));
        let sink = Arc::new(CaptureSink::new(path.clone()));
        match (self.start_capture)(sink.clone()) {
            Ok(capture) => {
                self.running = Some(Running { id, sink, capture });
                Ok(id)
            }
            Err(e) => {
                let _ = sink.close();
                let _ = std::fs::remove_file(&path);
                Err(e)
            }
        }
    }

    pub fn is_recording(&self) -> bool { self.running.is_some() }

    /// The microphone's level since the last call, 0…1 (0 when not recording).
    pub fn level(&self) -> f32 { self.running.as_ref().map_or(0.0, |r| r.sink.level()) }

    /// How long it has recorded so far.
    pub fn elapsed(&self) -> Time { self.running.as_ref().map_or(Time::ZERO, |r| r.sink.elapsed()) }

    /// The file being recorded.
    pub fn path(&self) -> Option<&Path> { self.running.as_ref().map(|r| r.sink.path.as_path()) }

    /// True when the recording stopped by itself (microphone unplugged, disk full); `error` says why.
    pub fn stopped_by_itself(&self) -> bool { self.running.as_ref().is_some_and(|r| r.sink.ended.load(Ordering::Acquire)) }

    pub fn error(&self) -> Option<String> { self.running.as_ref().and_then(|r| r.sink.failed.lock().clone()) }

    /// Stops and closes the file. None when nothing was recording, the recording was shorter than 0.3 s (its file
    /// is deleted) or the file couldn't be finished.
    pub fn stop(&mut self) -> Option<Recording> {
        let Running { id, sink, capture } = self.running.take()?;
        capture.stop();
        let duration = sink.elapsed();
        let closed = sink.close();
        let path = sink.path.clone();
        if closed.is_err() || duration.as_seconds() < MIN_SECONDS {
            let _ = std::fs::remove_file(&path);
            return None;
        }
        let file_name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        Some(Recording { id, path, file_name, duration })
    }

    /// Stops and deletes what was recorded.
    pub fn cancel(&mut self) {
        if let Some(Running { sink, capture, .. }) = self.running.take() {
            capture.stop();
            let _ = sink.close();
            let _ = std::fs::remove_file(&sink.path);
        }
    }
}

impl Default for VoiceRecorder {
    fn default() -> Self { Self::new() }
}

impl Drop for VoiceRecorder {
    fn drop(&mut self) {
        // Closing the app mid-recording keeps nothing half-placed: the file goes.
        self.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("destinova-rec-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn header_is_standard() {
        let h = wav_header(48000, 1, 960);
        assert_eq!(&h[0..4], b"RIFF");
        assert_eq!(u32::from_le_bytes(h[4..8].try_into().unwrap()), 996);
        assert_eq!(&h[8..16], b"WAVEfmt ");
        assert_eq!(u16::from_le_bytes([h[20], h[21]]), 1);
        assert_eq!(u16::from_le_bytes([h[22], h[23]]), 1);
        assert_eq!(u32::from_le_bytes(h[24..28].try_into().unwrap()), 48000);
        assert_eq!(u32::from_le_bytes(h[28..32].try_into().unwrap()), 96000);
        assert_eq!(u16::from_le_bytes([h[32], h[33]]), 2);
        assert_eq!(u16::from_le_bytes([h[34], h[35]]), 16);
        assert_eq!(&h[36..40], b"data");
        assert_eq!(u32::from_le_bytes(h[40..44].try_into().unwrap()), 960);
        let stereo = wav_header(44100, 2, 0);
        assert_eq!(u32::from_le_bytes(stereo[28..32].try_into().unwrap()), 176400);
    }

    #[test]
    fn writes_samples_and_keeps_the_header_current() {
        let dir = temp_dir("wav");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("a.wav");
        let mut w = WavWriter::create(&path, 10, 1).unwrap();
        w.write(&[0.0, 1.0, -1.0, 2.0, f32::NAN, 0.5]).unwrap();
        assert_eq!(w.frames(), 6);
        // Not yet a second: the header still says empty.
        assert_eq!(u32::from_le_bytes(std::fs::read(&path).unwrap()[40..44].try_into().unwrap()), 0);
        w.write(&[0.0; 5]).unwrap();
        // Past a second (10 samples): brought up to date while recording.
        assert_eq!(u32::from_le_bytes(std::fs::read(&path).unwrap()[40..44].try_into().unwrap()), 22);
        w.write(&[0.25]).unwrap();
        w.finish().unwrap();
        let bytes = std::fs::read(&path).unwrap();
        assert_eq!(bytes.len(), 44 + 24);
        assert_eq!(u32::from_le_bytes(bytes[40..44].try_into().unwrap()), 24);
        let s: Vec<i16> = bytes[44..].chunks(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
        assert_eq!(&s[..6], &[0, 32767, -32767, 32767, 0, 16384]);
        assert_eq!(s[11], 8192);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn meter_matches_the_ipad() {
        assert_eq!(meter_level(0.0), 0.0);
        assert_eq!(meter_level(1.0), 1.0);
        assert!((meter_level(10f64.powf(-25.0 / 20.0)) - 0.5).abs() < 1e-6);
        assert_eq!(meter_level(1e-4), 0.0);
        assert_eq!(meter_level(2.0), 1.0);
    }

    /// A pretend microphone: `seconds` of a 0.5 tone at 100 Hz rate, stereo, then it waits to be stopped.
    fn fake(seconds: f64, fail: Option<RecordError>) -> Arc<StartCapture> {
        Arc::new(move |sink: Arc<CaptureSink>| {
            if let Some(e) = fail.clone() { return Err(e); }
            sink.begin(100)?;
            let quit = Arc::new(AtomicBool::new(false));
            let n = (seconds * 100.0) as usize;
            sink.push(&vec![0.5; n * 2], 2);
            Ok(CaptureThread { quit, thread: None })
        })
    }

    #[test]
    fn records_stops_and_reports() {
        let dir = temp_dir("ok");
        let mut r = VoiceRecorder::with_capture(fake(1.0, None));
        let id = r.start(&dir).unwrap();
        assert!(r.is_recording());
        assert_eq!(r.start(&dir), Err(RecordError::Busy));
        assert_eq!(r.elapsed(), Time::seconds(1.0));
        assert!((r.level() - meter_level(0.5)).abs() < 1e-6);
        // Nothing new: the last level stays.
        assert!((r.level() - meter_level(0.5)).abs() < 1e-6);
        let done = r.stop().unwrap();
        assert_eq!(done.id, id);
        assert_eq!(done.file_name, format!("{id}.wav"));
        assert_eq!(done.duration, Time::seconds(1.0));
        assert_eq!(std::fs::metadata(&done.path).unwrap().len(), 44 + 200);
        assert!(!r.is_recording() && r.stop().is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn short_cancelled_and_failed_recordings_leave_nothing() {
        let dir = temp_dir("short");
        let mut r = VoiceRecorder::with_capture(fake(0.2, None));
        r.start(&dir).unwrap();
        let path = r.path().unwrap().to_path_buf();
        assert!(path.exists());
        assert!(r.stop().is_none());
        assert!(!path.exists());

        let mut r = VoiceRecorder::with_capture(fake(2.0, None));
        r.start(&dir).unwrap();
        let path = r.path().unwrap().to_path_buf();
        r.cancel();
        assert!(!path.exists() && !r.is_recording());

        let mut r = VoiceRecorder::with_capture(fake(2.0, Some(RecordError::NoMicrophone)));
        assert_eq!(r.start(&dir), Err(RecordError::NoMicrophone));
        assert!(!r.is_recording());
        assert!(RecordError::PermissionDenied.to_string().contains("Privacy"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn stopping_by_itself_keeps_the_sound() {
        let dir = temp_dir("lost");
        let mut r = VoiceRecorder::with_capture(fake(1.0, None));
        r.start(&dir).unwrap();
        assert!(!r.stopped_by_itself());
        r.running.as_ref().unwrap().sink.fail("The microphone was disconnected.".into());
        assert!(r.stopped_by_itself());
        assert_eq!(r.error().as_deref(), Some("The microphone was disconnected."));
        assert!(r.stop().is_some());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
