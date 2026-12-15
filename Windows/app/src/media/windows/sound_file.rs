//! Decoding one file's sound to 32-bit float samples with Media Foundation's source reader.

use super::com;
use crate::media::maths;
use std::path::Path;
use windows::core::Result;
use windows::Win32::Foundation::E_FAIL;
use windows::Win32::Media::MediaFoundation::*;

const AUDIO: u32 = MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32;

pub struct SoundFile {
    reader: IMFSourceReader,
    pub rate: u32,
    pub channels: usize,
}

/// A decoded chunk: when it starts in the file (seconds) and its interleaved samples.
pub struct Chunk {
    pub seconds: f64,
    pub samples: Vec<f32>,
}

impl SoundFile {
    /// Opens the file's first sound stream. It asks for the sound card's rate and channels (newer Windows converts
    /// both); whatever comes back is read from the reader and converted by the mixer if needed.
    pub fn open(path: &Path, rate: u32, channels: usize) -> Result<SoundFile> {
        let reader = com::open_reader(path, false, None)?;
        // SAFETY: plain calls on a reader we own; results checked.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
            reader.SetStreamSelection(AUDIO, true)?;
            let exact = (|| -> Result<()> {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
                t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float)?;
                t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, rate)?;
                t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, channels as u32)?;
                t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 32)?;
                t.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, channels as u32 * 4)?;
                t.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, rate * channels as u32 * 4)?;
                reader.SetCurrentMediaType(AUDIO, None, &t)
            })();
            if exact.is_err() {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
                t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float)?;
                reader.SetCurrentMediaType(AUDIO, None, &t)?;
            }
            let cur = reader.GetCurrentMediaType(AUDIO)?;
            if cur.GetGUID(&MF_MT_SUBTYPE)? != MFAudioFormat_Float { return Err(E_FAIL.into()); }
            let rate = cur.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND)?;
            let channels = cur.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS)? as usize;
            if rate == 0 || channels == 0 || channels > 32 { return Err(E_FAIL.into()); }
            Ok(SoundFile { reader, rate, channels })
        }
    }

    pub fn seek(&mut self, seconds: f64) -> Result<()> {
        com::seek(&self.reader, (seconds.max(0.0) * 10_000_000.0) as i64)
    }

    /// The next chunk of sound, or None at the end.
    pub fn read(&mut self) -> Result<Option<Chunk>> {
        for _ in 0..64 {
            let mut flags = 0u32;
            let mut stamp = 0i64;
            let mut sample: Option<IMFSample> = None;
            // SAFETY: every out-pointer points at a live local.
            unsafe { self.reader.ReadSample(AUDIO, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample))? };
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(E_FAIL.into()); }
            if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 {
                // SAFETY: plain getters.
                unsafe {
                    let cur = self.reader.GetCurrentMediaType(AUDIO)?;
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
            return Ok(Some(Chunk { seconds: maths::time_from_hns(stamp).as_seconds(), samples }));
        }
        Err(E_FAIL.into())
    }
}
