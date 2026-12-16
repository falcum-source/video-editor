//! Setting up Windows' component system (COM) and Media Foundation, the graphics chip's video decoder, and small
//! helpers shared by the rest of the engine.

use std::cell::Cell;
use std::path::Path;
use parking_lot::Mutex;
use std::sync::{Arc, Once};
use windows::core::{Interface, GUID, PCWSTR};
use windows::Win32::Foundation::LUID;
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_UNKNOWN};
use windows::Win32::Graphics::Dxgi::{CreateDXGIFactory1, IDXGIAdapter, IDXGIDevice, IDXGIFactory4};
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11Multithread, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_SDK_VERSION,
};
use windows::Win32::Media::MediaFoundation::{
    MFCreateAttributes, MFCreateDXGIDeviceManager, MFCreateSourceReaderFromURL, MFStartup, IMFAttributes,
    IMFDXGIDeviceManager, IMFSourceReader, MFSTARTUP_FULL, MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS,
    MF_SOURCE_READER_D3D_MANAGER, MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, MF_VERSION,
};
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PROPVARIANT};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::VT_I8;

/// Undoes this thread's COM set-up when the thread ends.
struct ComThread {
    initialised: Cell<bool>,
}

impl Drop for ComThread {
    fn drop(&mut self) {
        if self.initialised.get() {
            // SAFETY: balances the successful CoInitializeEx made on this same thread.
            unsafe { CoUninitialize() }
        }
    }
}

thread_local! {
    static COM: ComThread = const { ComThread { initialised: Cell::new(false) } };
}

static MF_STARTED: Once = Once::new();

/// Makes COM and Media Foundation usable on the calling thread. Cheap after the first call on a thread. A thread
/// the app already set up differently (single-threaded COM, for dialogs) keeps that set-up: Media Foundation's
/// objects work from either kind.
pub fn ensure() {
    COM.with(|c| {
        if !c.initialised.get() {
            // SAFETY: plain COM set-up; S_OK and S_FALSE both need a matching CoUninitialize, which Drop does.
            let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
            if hr.is_ok() { c.initialised.set(true); }
        }
    });
    MF_STARTED.call_once(|| {
        // SAFETY: once per process; Media Foundation stays up until the app ends.
        let _ = unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) };
    });
}

/// A path as Windows wants it: UTF-16 ending in a zero.
pub fn wide(path: &Path) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    path.as_os_str().encode_wide().chain(std::iter::once(0)).collect()
}

pub fn file_name(path: &Path) -> String {
    path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.display().to_string())
}

pub fn code(e: &windows::core::Error) -> u32 { e.code().0 as u32 }

/// A PROPVARIANT that is cleared when dropped (some kinds own memory).
pub struct Variant(pub PROPVARIANT);

impl Variant {
    pub fn i64(v: i64) -> Variant {
        let mut pv = PROPVARIANT::default();
        // SAFETY: writing the tag and the matching member of a zeroed union.
        unsafe {
            let inner = &mut *pv.Anonymous.Anonymous;
            inner.vt = VT_I8;
            inner.Anonymous.hVal = v;
        }
        Variant(pv)
    }
}

impl Drop for Variant {
    fn drop(&mut self) {
        // SAFETY: the variant was filled by Windows or by `i64`; clearing frees whatever it owns.
        let _ = unsafe { PropVariantClear(&mut self.0) };
    }
}

/// The graphics chip, shared by every video decoder so they decode in hardware. Media Foundation's device manager
/// is made for use from many threads (each decoder locks the device while it uses it).
struct Gpu {
    manager: IMFDXGIDeviceManager,
    device: ID3D11Device,
}

// SAFETY: the device is switched to multithread protection and the DXGI device manager is free-threaded; both are
// only used through their thread-safe methods.
unsafe impl Send for Gpu {}
unsafe impl Sync for Gpu {}

/// The decoders' device: not made yet (None), or made (Some, itself None when there is no usable graphics chip).
/// Replaced when the app's drawing device is on another graphics chip (`gpu_device_on`).
static GPU: Mutex<Option<Option<Arc<Gpu>>>> = Mutex::new(None);

/// A decoding device on `adapter` (None: Windows' default graphics chip).
fn make_gpu(adapter: Option<&IDXGIAdapter>) -> Option<Gpu> {
    ensure();
    // SAFETY: standard D3D11 device creation; every out-parameter is checked.
    unsafe {
        let mut device: Option<ID3D11Device> = None;
        // A given adapter needs the "unknown" driver type; the default one, "hardware".
        let driver = if adapter.is_some() { D3D_DRIVER_TYPE_UNKNOWN } else { D3D_DRIVER_TYPE_HARDWARE };
        D3D11CreateDevice(
            adapter,
            driver,
            Default::default(),
            D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            None,
        )
        .ok()?;
        let device = device?;
        // Several decoders on several threads share this device.
        if let Ok(mt) = device.cast::<ID3D11Multithread>() {
            let _ = mt.SetMultithreadProtected(true);
        }
        let mut token = 0u32;
        let mut manager: Option<IMFDXGIDeviceManager> = None;
        MFCreateDXGIDeviceManager(&mut token, &mut manager).ok()?;
        let manager = manager?;
        manager.ResetDevice(&device, token).ok()?;
        Some(Gpu { manager, device })
    }
}

fn gpu() -> Option<Arc<Gpu>> {
    GPU.lock().get_or_insert_with(|| make_gpu(None).map(Arc::new)).clone()
}

/// The shared video decoding device, or None when there is no usable graphics chip (then decoding is in software).
pub fn gpu_manager() -> Option<IMFDXGIDeviceManager> { gpu().map(|g| g.manager.clone()) }

/// The decoders' Direct3D 11 device (for sharing their pictures with the app's graphics device, card.rs).
pub fn gpu_device() -> Option<ID3D11Device> { gpu().map(|g| g.device.clone()) }

/// The adapter a device is on.
pub fn luid_of(device: &ID3D11Device) -> Option<LUID> {
    // SAFETY: plain queries on a live device.
    unsafe { Some(device.cast::<IDXGIDevice>().ok()?.GetAdapter().ok()?.GetDesc().ok()?.AdapterLuid) }
}

/// The decoders' device on the graphics chip `luid` (the app's drawing device's), so their pictures can be handed
/// to it without a copy: Windows' default chip isn't always the one drawing (a laptop with two). From now on, new
/// decoders use it; those already open keep theirs.
pub fn gpu_device_on(luid: LUID) -> Option<ID3D11Device> {
    let same = |l: LUID| (l.LowPart, l.HighPart) == (luid.LowPart, luid.HighPart);
    if let Some(d) = gpu_device() {
        if luid_of(&d).is_some_and(same) { return Some(d); }
    }
    // SAFETY: a DXGI factory, asked for the adapter with this LUID.
    let adapter: IDXGIAdapter = unsafe { CreateDXGIFactory1::<IDXGIFactory4>().ok()?.EnumAdapterByLuid(luid).ok()? };
    let made = Arc::new(make_gpu(Some(&adapter))?);
    let device = made.device.clone();
    *GPU.lock() = Some(Some(made));
    Some(device)
}

/// Opens a file with Media Foundation's source reader. `video` asks for colour conversion and scaling to be done
/// by the reader (on the graphics chip when `gpu` is given).
pub fn open_reader(path: &Path, video: bool, gpu: Option<&IMFDXGIDeviceManager>) -> windows::core::Result<IMFSourceReader> {
    ensure();
    let url = wide(path);
    // SAFETY: attribute store and reader creation; `url` outlives the call.
    unsafe {
        let mut attrs: Option<IMFAttributes> = None;
        MFCreateAttributes(&mut attrs, 3)?;
        let attrs = attrs.ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
        if video {
            attrs.SetUINT32(&MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1)?;
            attrs.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1)?;
            if let Some(m) = gpu { attrs.SetUnknown(&MF_SOURCE_READER_D3D_MANAGER, m)?; }
        }
        MFCreateSourceReaderFromURL(PCWSTR(url.as_ptr()), &attrs)
    }
}

/// One sound track of a file as the reader knows it.
pub struct AudioTrack {
    /// Its stream number in the reader.
    pub stream: u32,
    pub channels: usize,
    /// The name the file gives it ("Mic", "Game"), when it gives one.
    pub name: Option<String>,
    pub language: Option<String>,
}

/// A text attribute of a stream (its name, its language) as the file states it.
fn stream_text(reader: &IMFSourceReader, stream: u32, key: &GUID) -> Option<String> {
    use windows::Win32::System::Com::{CoTaskMemFree, StructuredStorage::PropVariantToStringAlloc};
    // SAFETY: the attribute is read into a variant that is cleared when dropped; the string it gives is freed once read.
    unsafe {
        let value = Variant(reader.GetPresentationAttribute(stream, key).ok()?);
        let text = PropVariantToStringAlloc(&value.0).ok()?;
        let s = text.to_string().ok();
        CoTaskMemFree(Some(text.0 as *const _));
        s.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
    }
}

/// A file's sound tracks in order. A file with one sound track gives one; a file without sound, none. (Track 0 is
/// what `MF_SOURCE_READER_FIRST_AUDIO_STREAM` reads.)
pub fn audio_tracks(reader: &IMFSourceReader) -> Vec<AudioTrack> {
    use windows::Win32::Media::MediaFoundation::{MFMediaType_Audio, MF_MT_AUDIO_NUM_CHANNELS, MF_MT_MAJOR_TYPE, MF_SD_LANGUAGE, MF_SD_STREAM_NAME};
    let mut out = vec![];
    for stream in 0..64u32 {
        // SAFETY: plain getters on a reader we hold; an error means there is no such stream.
        let Ok(t) = (unsafe { reader.GetNativeMediaType(stream, 0) }) else { break };
        let is_audio = unsafe { t.GetGUID(&MF_MT_MAJOR_TYPE) }.is_ok_and(|g| g == MFMediaType_Audio);
        if is_audio {
            let channels = unsafe { t.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS) }.unwrap_or(0) as usize;
            out.push(AudioTrack { stream, channels, name: stream_text(reader, stream, &MF_SD_STREAM_NAME), language: stream_text(reader, stream, &MF_SD_LANGUAGE) });
        }
    }
    out
}

/// The reader's stream number of the file's `ordinal`-th sound track (0: the first).
pub fn audio_stream_number(reader: &IMFSourceReader, ordinal: usize) -> Option<u32> {
    if ordinal == 0 { return Some(windows::Win32::Media::MediaFoundation::MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32); }
    audio_tracks(reader).get(ordinal).map(|t| t.stream)
}

/// Seeks a reader to `hns` (100 ns units).
pub fn seek(reader: &IMFSourceReader, hns: i64) -> windows::core::Result<()> {
    let pos = Variant::i64(hns.max(0));
    // SAFETY: GUID_NULL means 100 ns units; the variant lives through the call.
    unsafe { reader.SetCurrentPosition(&GUID::zeroed(), &pos.0) }
}
