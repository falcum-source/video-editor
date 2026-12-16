//! Decoding one file's sound to 32-bit float samples with Media Foundation's source reader.

use super::com;
use crate::media::maths;
use std::path::Path;
use windows::core::Result;
use windows::Win32::Foundation::E_FAIL;
use windows::Win32::Media::MediaFoundation::*;

const FIRST_AUDIO: u32 = MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32;

/// Which of a file's sound tracks to play (`Clip::audio_stream`): a file can hold several (an OBS recording's game,
/// microphone and voice chat).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Streams {
    /// The first (all a file with one has).
    #[default]
    First,
    /// The n-th sound track (0 = the first).
    One(usize),
    /// Every sound track, added together.
    All,
}

pub struct SoundFile {
    reader: IMFSourceReader,
    pub rate: u32,
    pub channels: usize,
    /// The reader's streams being read (one, or several added together).
    streams: Vec<u32>,
    sum: maths::StreamSum,
}

/// A decoded chunk: when it starts in the file (seconds) and its interleaved samples.
pub struct Chunk {
    pub seconds: f64,
    pub samples: Vec<f32>,
}

/// The reader's stream numbers of a file's sound tracks, in order.
pub fn audio_streams(reader: &IMFSourceReader) -> Vec<u32> {
    let mut out = vec![];
    for i in 0..64u32 {
        // SAFETY: plain getters on a reader we hold; an index past the last stream ends the loop.
        let Ok(t) = (unsafe { reader.GetNativeMediaType(i, 0) }) else { break };
        if unsafe { t.GetGUID(&MF_MT_MAJOR_TYPE) }.is_ok_and(|g| g == MFMediaType_Audio) { out.push(i); }
    }
    out
}

/// Asks for float samples on a stream: at `wanted` rate and channels when given and Windows can convert to it.
/// Gives the rate and channels it got.
unsafe fn set_float(reader: &IMFSourceReader, stream: u32, wanted: Option<(u32, usize)>) -> Result<(u32, usize)> {
    let exact = (|| -> Result<()> {
        let Some((rate, channels)) = wanted else { return Err(E_FAIL.into()) };
        let t = MFCreateMediaType()?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
        t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float)?;
        t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, rate)?;
        t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, channels as u32)?;
        t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 32)?;
        t.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, channels as u32 * 4)?;
        t.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, rate * channels as u32 * 4)?;
        reader.SetCurrentMediaType(stream, None, &t)
    })();
    if exact.is_err() {
        let t = MFCreateMediaType()?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
        t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float)?;
        reader.SetCurrentMediaType(stream, None, &t)?;
    }
    let cur = reader.GetCurrentMediaType(stream)?;
    if cur.GetGUID(&MF_MT_SUBTYPE)? != MFAudioFormat_Float { return Err(E_FAIL.into()); }
    let rate = cur.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND)?;
    let channels = cur.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS)? as usize;
    if rate == 0 || channels == 0 || channels > 32 { return Err(E_FAIL.into()); }
    Ok((rate, channels))
}

impl SoundFile {
    /// Opens the file's first sound stream. It asks for the sound card's rate and channels (newer Windows converts
    /// both); whatever comes back is read from the reader and converted by the mixer if needed.
    pub fn open(path: &Path, rate: u32, channels: usize) -> Result<SoundFile> { Self::open_as(path, Some((rate, channels)), Streams::First) }

    /// As `open`, for the sound tracks a clip plays.
    pub fn open_streams(path: &Path, rate: u32, channels: usize, streams: Streams) -> Result<SoundFile> {
        Self::open_as(path, Some((rate, channels)), streams)
    }

    /// Opens the file's first sound stream at its own rate and channels (for its waveform).
    pub fn open_native(path: &Path) -> Result<SoundFile> { Self::open_as(path, None, Streams::First) }

    /// As `open_native`, for one sound track.
    pub fn open_native_stream(path: &Path, stream: usize) -> Result<SoundFile> { Self::open_as(path, None, Streams::One(stream)) }

    fn open_as(path: &Path, wanted: Option<(u32, usize)>, streams: Streams) -> Result<SoundFile> {
        let reader = com::open_reader(path, false, None)?;
        let all = audio_streams(&reader);
        let mut chosen: Vec<u32> = match streams {
            Streams::First => vec![FIRST_AUDIO],
            // A track the file doesn't have: silent, as on the iPad, rather than another one.
            Streams::One(n) => vec![*all.get(n).ok_or(windows::core::Error::from(E_FAIL))?],
            Streams::All if all.len() > 1 => all.clone(),
            Streams::All => vec![FIRST_AUDIO],
        };
        // SAFETY: plain calls on a reader we own; results checked.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
            let (mut rate, mut channels) = (0, 0);
            let mut usable = vec![];
            for (k, &stream) in chosen.iter().enumerate() {
                reader.SetStreamSelection(stream, true)?;
                match set_float(&reader, stream, wanted) {
                    Ok(format) if k == 0 => { (rate, channels) = format; usable.push(stream); }
                    // Tracks are added sample by sample: only those that come at the first one's format.
                    Ok(format) if format == (rate, channels) => usable.push(stream),
                    Err(e) if k == 0 => return Err(e),
                    _ => { reader.SetStreamSelection(stream, false)?; }
                }
            }
            chosen = usable;
            let sum = maths::StreamSum::new(chosen.len(), channels);
            Ok(SoundFile { reader, rate, channels, streams: chosen, sum })
        }
    }

    pub fn seek(&mut self, seconds: f64) -> Result<()> {
        self.sum = maths::StreamSum::new(self.streams.len(), self.channels);
        com::seek(&self.reader, (seconds.max(0.0) * 10_000_000.0) as i64)
    }

    /// The next chunk of one stream (its time in seconds and samples), or None at its end.
    fn read_stream(&mut self, stream: u32, may_change: bool) -> Result<Option<(f64, Vec<f32>)>> {
        for _ in 0..64 {
            let mut flags = 0u32;
            let mut stamp = 0i64;
            let mut sample: Option<IMFSample> = None;
            // SAFETY: every out-pointer points at a live local.
            unsafe { self.reader.ReadSample(stream, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample))? };
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(E_FAIL.into()); }
            if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 {
                // Several tracks are added sample by sample, so a change of format there ends the reading.
                if !may_change { return Err(E_FAIL.into()); }
                // SAFETY: plain getters.
                unsafe {
                    let cur = self.reader.GetCurrentMediaType(stream)?;
                    self.rate = cur.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND)?.max(1);
                    self.channels = (cur.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS)? as usize).clamp(1, 32);
                }
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { return Ok(None); }
            let Some(sample) = sample else { continue };
            // SAFETY: the buffer is locked while read and unlocked right after; the slice stays within it.
            let samples = unsafe {
                let buffer = sample.ConvertToContiguousBuffer()?;
                let mut data = std::ptr::null_mut();
                let mut len = 0u32;
                buffer.Lock(&mut data, None, Some(&mut len))?;
                let out = if data.is_null() {
                    Vec::new()
                } else {
                    std::slice::from_raw_parts(data as *const u8, len as usize)
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .map(|b| f32::from_le_bytes(*b))
                        .collect()
                };
                let _ = buffer.Unlock();
                out
            };
            return Ok(Some((maths::time_from_hns(stamp).as_seconds(), samples)));
        }
        Err(E_FAIL.into())
    }

    /// The next chunk of sound, or None at the end. With several tracks, their sum.
    pub fn read(&mut self) -> Result<Option<Chunk>> {
        if self.streams.len() <= 1 {
            let stream = self.streams.first().copied().unwrap_or(FIRST_AUDIO);
            return Ok(self.read_stream(stream, true)?.map(|(seconds, samples)| Chunk { seconds, samples }));
        }
        let rate = self.rate.max(1) as f64;
        for _ in 0..64 {
            for k in self.sum.wanted() {
                match self.read_stream(self.streams[k], false)? {
                    None => self.sum.end(k),
                    Some((seconds, samples)) => self.sum.push(k, (seconds * rate).round() as i64, &samples),
                }
            }
            match self.sum.take() {
                maths::Summed::Ended => return Ok(None),
                maths::Summed::Waiting => continue,
                maths::Summed::Sound(first, samples) => return Ok(Some(Chunk { seconds: first as f64 / rate, samples })),
            }
        }
        Err(E_FAIL.into())
    }
}

/// A file's sound for the 48 kHz mix (`mix::OfflineMix`): stereo, numbered from the file's start.
pub struct FileSound {
    file: SoundFile,
    ended: bool,
}

impl FileSound {
    pub fn open(path: &Path, from: editor_core::Time) -> Result<FileSound> {
        let mut file = SoundFile::open(path, crate::media::mix::SAMPLE_RATE, 2)?;
        // A little early: a seek may land a little late, and the mixer skips what comes before.
        let at = from.as_seconds() - 0.1;
        if at > 0.0 { file.seek(at)?; }
        Ok(FileSound { file, ended: false })
    }
}

impl crate::media::mix::SoundSource for FileSound {
    fn rate(&self) -> u32 { self.file.rate }

    fn read(&mut self) -> Option<(i64, Vec<f32>)> {
        if self.ended { return None; }
        match self.file.read() {
            Ok(Some(chunk)) => {
                let first = (chunk.seconds * self.file.rate as f64).round() as i64;
                Some((first, stereo(&chunk.samples, self.file.channels)))
            }
            Ok(None) | Err(_) => {
                self.ended = true;
                None
            }
        }
    }
}

/// Mono doubled, stereo as it is, more channels: the first two (front left and right).
fn stereo(samples: &[f32], channels: usize) -> Vec<f32> {
    match channels {
        0 => Vec::new(),
        1 => samples.iter().flat_map(|&s| [s, s]).collect(),
        2 => samples.to_vec(),
        n => samples.chunks_exact(n).flat_map(|c| [c[0], c[1]]).collect(),
    }
}

/// Reads a whole file's sound into its waveform, at the file's own rate.
pub fn read_waveform(path: &Path) -> std::result::Result<crate::media::waveform::Waveform, String> {
    let mut file = SoundFile::open_native(path).map_err(|e| e.message())?;
    let mut builder = crate::media::waveform::WaveformBuilder::new(file.rate as f64, file.channels);
    let channels = file.channels;
    loop {
        match file.read() {
            Ok(Some(chunk)) => {
                // The format can change mid-file (rarely): the waveform keeps the first.
                if file.channels != channels { return Err("The sound's format changed partway.".into()); }
                builder.append(&chunk.samples);
            }
            Ok(None) => break,
            Err(e) => return Err(e.message()),
        }
    }
    Ok(builder.finish())
}
