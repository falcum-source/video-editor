//! Recording the default microphone with WASAPI (shared mode, woken by an event) for voice-overs. The thread
//! only converts the sound card's samples to floats and hands them to the `CaptureSink`, which writes the file.

use super::com;
use crate::media::recording::{CaptureSink, CaptureThread, RecordError};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;
use windows::core::{HRESULT, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, E_ACCESSDENIED, HANDLE};
use windows::Win32::Media::Audio::*;
use windows::Win32::Media::KernelStreaming::{KSDATAFORMAT_SUBTYPE_PCM, WAVE_FORMAT_EXTENSIBLE};
use windows::Win32::Media::Multimedia::{KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, WAVE_FORMAT_IEEE_FLOAT};
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_ALL, STGM_READ};
use windows::Win32::Foundation::PROPERTYKEY;
use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

/// A second of buffer in the sound card: writing to disk may pause now and then without losing sound.
const BUFFER_HNS: i64 = 10_000_000;
/// "Element not found" (HRESULT_FROM_WIN32(ERROR_NOT_FOUND)): what Windows says when there is no microphone.
const E_NOTFOUND: HRESULT = HRESULT(0x8007_0490_u32 as i32);

#[derive(Clone, Copy)]
enum SampleFormat { F32, I16, I32 }

/// The open microphone.
struct Mic {
    client: IAudioClient,
    capture: IAudioCaptureClient,
    event: HANDLE,
    rate: u32,
    channels: usize,
    block: usize,
    format: SampleFormat,
}

impl Drop for Mic {
    fn drop(&mut self) {
        // SAFETY: stopping a client we own (harmless if not started) and closing our own event.
        unsafe {
            let _ = self.client.Stop();
            let _ = CloseHandle(self.event);
        }
    }
}

/// Frees the mix format Windows allocated.
struct TaskMem(*mut WAVEFORMATEX);
impl Drop for TaskMem {
    fn drop(&mut self) {
        // SAFETY: the pointer came from GetMixFormat, which allocates with CoTaskMemAlloc.
        unsafe { CoTaskMemFree(Some(self.0 as *const _)) }
    }
}

/// Puts a Windows error in the user's words.
fn explain(e: &windows::core::Error) -> RecordError {
    let code = e.code();
    if code == E_NOTFOUND || code == AUDCLNT_E_DEVICE_INVALIDATED { return RecordError::NoMicrophone; }
    if code == E_ACCESSDENIED { return RecordError::PermissionDenied; }
    RecordError::Failed(e.message())
}

impl Mic {
    fn open() -> Result<Mic, RecordError> {
        com::ensure();
        // SAFETY: standard WASAPI set-up; the mix format is read without assuming alignment and freed after use.
        unsafe {
            let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| explain(&e))?;
            // The microphone chosen for voice-overs, else (or if it was unplugged) Windows' default.
            let chosen = crate::media::recording::chosen_microphone().and_then(|id| {
                let wide: Vec<u16> = id.encode_utf16().chain(std::iter::once(0)).collect();
                devices.GetDevice(PCWSTR(wide.as_ptr())).ok()
            });
            let endpoint = match chosen {
                Some(device) => device,
                None => devices.GetDefaultAudioEndpoint(eCapture, eConsole).map_err(|e| explain(&e))?,
            };
            // Windows' privacy switch for the microphone shows up here (or at Initialize) as "access denied".
            let client: IAudioClient = endpoint.Activate(CLSCTX_ALL, None).map_err(|e| explain(&e))?;
            let mix = TaskMem(client.GetMixFormat().map_err(|e| explain(&e))?);
            if mix.0.is_null() { return Err(RecordError::Failed("the microphone gave no format".into())); }
            let wf: WAVEFORMATEX = std::ptr::read_unaligned(mix.0);
            let (tag, channels, rate, bits, block, extra) =
                (wf.wFormatTag as u32, wf.nChannels as usize, wf.nSamplesPerSec, wf.wBitsPerSample, wf.nBlockAlign as usize, wf.cbSize);
            let (float, pcm) = if tag == WAVE_FORMAT_EXTENSIBLE && extra >= 22 {
                let ext: WAVEFORMATEXTENSIBLE = std::ptr::read_unaligned(mix.0 as *const WAVEFORMATEXTENSIBLE);
                let sub = ext.SubFormat;
                (sub == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, sub == KSDATAFORMAT_SUBTYPE_PCM)
            } else {
                (tag == WAVE_FORMAT_IEEE_FLOAT, tag == WAVE_FORMAT_PCM)
            };
            let format = match (float, pcm, bits) {
                (true, _, 32) => SampleFormat::F32,
                (_, true, 16) => SampleFormat::I16,
                (_, true, 32) => SampleFormat::I32,
                _ => return Err(RecordError::Failed("the microphone's sound format isn't one this app reads".into())),
            };
            let bytes = (bits / 8) as usize;
            if channels == 0 || rate == 0 || block < channels * bytes {
                return Err(RecordError::Failed("the microphone gave a damaged format".into()));
            }
            client
                .Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, BUFFER_HNS, 0, mix.0, None)
                .map_err(|e| explain(&e))?;
            let event = CreateEventW(None, false, false, None).map_err(|e| explain(&e))?;
            let capture = (|| -> windows::core::Result<IAudioCaptureClient> {
                client.SetEventHandle(event)?;
                client.GetService()
            })();
            match capture {
                Ok(capture) => Ok(Mic { client, capture, event, rate, channels, block, format }),
                Err(e) => {
                    let _ = CloseHandle(event);
                    Err(explain(&e))
                }
            }
        }
    }

    /// Hands every packet waiting in the sound card to the sink.
    fn drain(&self, sink: &CaptureSink, samples: &mut Vec<f32>) -> windows::core::Result<()> {
        // SAFETY: each packet's buffer holds `frames * block` bytes from GetBuffer until ReleaseBuffer.
        unsafe {
            while self.capture.GetNextPacketSize()? > 0 {
                let mut data: *mut u8 = std::ptr::null_mut();
                let mut frames = 0u32;
                let mut flags = 0u32;
                self.capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                let n = frames as usize;
                if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 || data.is_null() {
                    sink.silence(n);
                } else {
                    let raw = std::slice::from_raw_parts(data, n * self.block);
                    samples.clear();
                    for frame in raw.chunks_exact(self.block) {
                        for c in 0..self.channels {
                            samples.push(match self.format {
                                SampleFormat::F32 => f32::from_le_bytes(frame[c * 4..c * 4 + 4].try_into().unwrap_or_default()),
                                SampleFormat::I16 => {
                                    i16::from_le_bytes(frame[c * 2..c * 2 + 2].try_into().unwrap_or_default()) as f32 / 32768.0
                                }
                                SampleFormat::I32 => {
                                    (i32::from_le_bytes(frame[c * 4..c * 4 + 4].try_into().unwrap_or_default()) as f64
                                        / 2_147_483_648.0) as f32
                                }
                            });
                        }
                    }
                    sink.push(samples, self.channels);
                }
                self.capture.ReleaseBuffer(frames)?;
            }
        }
        Ok(())
    }
}

/// Windows' name of a sound device (PKEY_Device_FriendlyName), written out here to need no more of the `windows`
/// crate's features.
const FRIENDLY_NAME: PROPERTYKEY = PROPERTYKEY {
    fmtid: windows::core::GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0),
    pid: 14,
};

/// The microphones that are plugged in and on, with their names, in Windows' order.
pub fn microphones() -> Vec<crate::media::recording::Microphone> { endpoints(eCapture, "Microphone") }

/// The speakers and headphones that are plugged in and on, with their names, in Windows' order.
pub fn output_devices() -> Vec<crate::media::recording::Microphone> { endpoints(eRender, "Speakers") }

fn endpoints(flow: EDataFlow, fallback: &str) -> Vec<crate::media::recording::Microphone> {
    com::ensure();
    let mut out = vec![];
    // SAFETY: standard device enumeration; every string Windows allocates is freed once copied.
    unsafe {
        let Ok(devices) = CoCreateInstance::<_, IMMDeviceEnumerator>(&MMDeviceEnumerator, None, CLSCTX_ALL) else { return out };
        let Ok(list) = devices.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE) else { return out };
        let count = list.GetCount().unwrap_or(0);
        for i in 0..count {
            let Ok(device) = list.Item(i) else { continue };
            let Ok(raw_id) = device.GetId() else { continue };
            let id = raw_id.to_string().unwrap_or_default();
            CoTaskMemFree(Some(raw_id.0 as *const _));
            let name = device.OpenPropertyStore(STGM_READ).ok()
                .and_then(|store| store.GetValue(&FRIENDLY_NAME).ok())
                .and_then(|value| PropVariantToStringAlloc(&value).ok())
                .map(|text| {
                    let s = text.to_string().unwrap_or_default();
                    CoTaskMemFree(Some(text.0 as *const _));
                    s
                })
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("{fallback} {}", i + 1));
            if !id.is_empty() { out.push(crate::media::recording::Microphone { id, name }); }
        }
    }
    out
}

/// Opens the chosen (or default) microphone and records into `sink` on a thread of its own. Returns once recording has
/// started, or with why it couldn't (no microphone, not allowed, the file couldn't be made).
pub fn start_capture(sink: Arc<CaptureSink>) -> Result<CaptureThread, RecordError> {
    let quit = Arc::new(AtomicBool::new(false));
    let (tx, rx) = mpsc::channel::<Result<(), RecordError>>();
    let q = quit.clone();
    let thread = std::thread::Builder::new()
        .name("voice-over".into())
        .spawn(move || {
            com::ensure();
            let mic = match Mic::open() {
                Ok(m) => m,
                Err(e) => {
                    let _ = tx.send(Err(e));
                    return;
                }
            };
            if let Err(e) = sink.begin(mic.rate) {
                let _ = tx.send(Err(e));
                return;
            }
            // SAFETY: starting our own, initialised client.
            if let Err(e) = unsafe { mic.client.Start() } {
                let _ = tx.send(Err(explain(&e)));
                return;
            }
            let _ = tx.send(Ok(()));
            let mut samples = Vec::new();
            while !q.load(Ordering::Acquire) {
                // SAFETY: waiting on our own event; the timeout keeps the thread responsive to `quit`.
                unsafe { WaitForSingleObject(mic.event, 100) };
                if let Err(e) = mic.drain(&sink, &mut samples) {
                    sink.fail(match explain(&e) {
                        RecordError::NoMicrophone => "The microphone was disconnected.".into(),
                        other => other.to_string(),
                    });
                    return;
                }
            }
            // What arrived between the last wake and the stop.
            let _ = mic.drain(&sink, &mut samples);
        })
        .map_err(|e| RecordError::Failed(e.to_string()))?;
    match rx.recv() {
        Ok(Ok(())) => Ok(CaptureThread { quit, thread: Some(thread) }),
        Ok(Err(e)) => {
            let _ = thread.join();
            Err(e)
        }
        Err(_) => {
            let _ = thread.join();
            Err(RecordError::Failed("the recording thread stopped".into()))
        }
    }
}
