//! Decoded pictures handed to the app's graphics device without a copy through memory (zero-copy decoding).
//!
//! Media Foundation decodes on its own Direct3D 11 device (com.rs); the app draws with wgpu on Direct3D 12. A
//! decoded NV12 picture is copied, on the graphics chip, into a texture both APIs can open (an NT shared handle),
//! which wgpu then takes as its own NV12 texture. The picture never leaves the card. The shared textures are kept
//! in a pool and reused once nothing holds the picture any more (`CardFrame::keep`).
//!
//! wgpu's Direct3D 12 back end uses an older version of the `windows` crate than the app: its device and resource
//! are passed between the two as the COM pointers they are (both versions' interface types are one pointer).

use crate::media::maths::Crop;
use crate::media::CardFrame;
use parking_lot::Mutex;
use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use windows::core::{Interface, BOOL, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, GENERIC_ALL};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Direct3D12::{ID3D12Device, ID3D12Resource};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{IDXGIDevice, IDXGIResource1};
use windows::Win32::Media::MediaFoundation::{IMFDXGIBuffer, IMFSample, IMFSourceReader};

struct Shared {
    d11: ID3D11Texture2D,
    texture: wgpu::Texture,
    size: (u32, u32),
    keep: Arc<()>,
    /// When it was last handed out, so the longest unused goes first when the pool is over its budget.
    used: std::time::Instant,
    /// Since when nothing has held it (None while held).
    free_since: Option<std::time::Instant>,
}

/// A picture let go is reused for another only after this long: the frame drawn from it may still be on its way
/// through the graphics card (its drawing submitted, not yet done), and the decoders' device, on a queue of its
/// own, would otherwise copy a newer picture into it first, so that frame showed another moment.
const SETTLE: std::time::Duration = std::time::Duration::from_millis(100);

/// Whether a pool picture can take a new one: nothing holds it, and nothing has for `SETTLE`.
fn reusable(held: bool, free_since: Option<std::time::Instant>, now: std::time::Instant) -> bool {
    !held && free_since.is_some_and(|f| now.saturating_duration_since(f) >= SETTLE)
}

impl Shared {
    fn bytes(&self) -> u64 { self.size.0 as u64 * self.size.1 as u64 * 3 / 2 }
}

/// A copy on the decoders' device, finished when its event query says so.
#[derive(Debug)]
struct Copying {
    query: ID3D11Query,
    context: ID3D11DeviceContext,
    done: AtomicBool,
}

// SAFETY: the decoders' device is multithread protected (com.rs), so its immediate context may be asked about the
// query from the drawing thread.
unsafe impl Send for Copying {}
unsafe impl Sync for Copying {}

impl crate::media::CardCopy for Copying {
    fn wait(&self) {
        if self.done.load(Ordering::Acquire) { return; }
        let started = std::time::Instant::now();
        loop {
            let mut done = BOOL(0);
            // SAFETY: asks about our own query, into a local of the size given.
            let ok = unsafe { self.context.GetData(&self.query, Some(&mut done as *mut BOOL as *mut _), std::mem::size_of::<BOOL>() as u32, 0) };
            if (ok.is_ok() && done.as_bool()) || started.elapsed() > std::time::Duration::from_millis(500) { break; }
            std::thread::yield_now();
        }
        self.done.store(true, Ordering::Release);
    }
}

/// The bridge from the decoders' Direct3D 11 device to one wgpu device.
pub struct CardShare {
    d11: ID3D11Device,
    context: ID3D11DeviceContext,
    d12: ID3D12Device,
    device: wgpu::Device,
    pool: Mutex<Vec<Shared>>,
}

// SAFETY: the D3D11 device is multithread protected (com.rs) and the pool is behind a lock; D3D12 devices are
// free-threaded.
unsafe impl Send for CardShare {}
unsafe impl Sync for CardShare {}

/// Card memory the shared pictures may take at most: as much as the decoded-picture cache holds (each picture it
/// keeps is one of these) and some more for those being drawn. Counted in bytes like the cache, so the pool never
/// runs out before the cache is full: a picture that can't be shared fails, and its file then decodes on the
/// processor.
fn most_bytes() -> usize { crate::media::scheduler::budget() + (96 << 20) }

fn bytes(size: (u32, u32)) -> usize { size.0 as usize * size.1 as usize * 3 / 2 }
/// Bytes of free (unheld) pictures kept for reuse at most: about 20 4K pictures. Held ones (in the frame cache,
/// which has its own budget, or being drawn) aren't counted against it.
const FREE_BUDGET: u64 = 256 << 20;

impl CardShare {
    /// For `device` when it is Direct3D 12 on the same graphics chip as the decoders and takes NV12 textures.
    pub fn new(device: &wgpu::Device) -> Option<CardShare> { Self::try_new(device).ok() }

    /// As `new`, with why not in words (for the self-test and the readout).
    pub fn try_new(device: &wgpu::Device) -> Result<CardShare, String> {
        if !device.features().contains(wgpu::Features::TEXTURE_FORMAT_NV12) { return Err("the graphics device has no NV12 textures".into()); }
        // SAFETY: the hal device lives while `hal` does; its D3D12 device is AddRef'd (cloned) before use.
        let d12 = unsafe {
            let hal = device.as_hal::<wgpu::hal::api::Dx12>().ok_or("the graphics device isn't Direct3D 12")?;
            // The same COM pointer under the app's version of the interface; not released here (ManuallyDrop),
            // the clone holds its own reference.
            let borrowed: ManuallyDrop<ID3D12Device> = ManuallyDrop::new(std::mem::transmute_copy(hal.raw_device()));
            (*borrowed).clone()
        };
        // The decoders on the drawing device's graphics chip.
        // SAFETY: a plain query on a live device.
        let luid = unsafe { d12.GetAdapterLuid() };
        let d11 = super::com::gpu_device_on(luid).ok_or("no Direct3D 11 video device on the drawing device's graphics chip")?;
        // SAFETY: plain queries on live devices.
        unsafe {
            let adapter = d11.cast::<IDXGIDevice>().and_then(|d| d.GetAdapter()).map_err(|e| e.message())?;
            let desc = adapter.GetDesc().map_err(|e| e.message())?;
            let a = desc.AdapterLuid;
            let b = d12.GetAdapterLuid();
            if (a.LowPart, a.HighPart) != (b.LowPart, b.HighPart) {
                let name = String::from_utf16_lossy(&desc.Description).trim_end_matches('\0').to_string();
                return Err(format!("the decoders are on another graphics chip ({name})"));
            }
            let context = d11.GetImmediateContext().map_err(|e| e.message())?;
            Ok(CardShare { d11, context, d12, device: device.clone(), pool: Mutex::new(vec![]) })
        }
    }

    /// A Direct3D 12 drawing device with NV12 textures on the decoders' graphics chip, as a window there would have
    /// (for the self-test: on a machine whose drawing device is a chip that can't decode video).
    pub fn device_on_decoders_chip() -> Result<wgpu::Device, String> {
        let d11 = super::com::gpu_device().ok_or("no Direct3D 11 video device")?;
        let want = super::com::luid_of(&d11).ok_or("the decoders' chip has no LUID")?;
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor { backends: wgpu::Backends::DX12, ..Default::default() });
        let mut seen = vec![];
        for adapter in instance.enumerate_adapters(wgpu::Backends::DX12) {
            seen.push(adapter.get_info().name);
            if adapter_luid(&adapter).is_none_or(|l| (l.LowPart, l.HighPart) != (want.LowPart, want.HighPart)) { continue; }
            let nv12 = wgpu::Features::TEXTURE_FORMAT_NV12;
            if !adapter.features().contains(nv12) { return Err("the decoders' chip has no NV12 textures in Direct3D 12".into()); }
            let desc = wgpu::DeviceDescriptor { label: Some("decoders' chip"), required_features: nv12, required_limits: adapter.limits(), ..Default::default() };
            let (device, _queue) = crate::render::gpu::pollster_free_wait(adapter.request_device(&desc)).map_err(|e| e.to_string())?;
            return Ok(device);
        }
        Err(format!("Direct3D 12 doesn't list the decoders' chip (it lists {})", seen.join(", ")))
    }

    /// A source reader for `path` decoding its video on the decoders' graphics chip into NV12 at the file's size,
    /// for pictures handed over with `share` (the export's).
    pub fn open_reader(&self, path: &std::path::Path) -> windows::core::Result<IMFSourceReader> {
        use windows::Win32::Media::MediaFoundation::*;
        let manager = super::com::gpu_manager().ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
        let reader = super::com::open_reader(path, true, Some(&manager))?;
        let video = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
        // SAFETY: plain calls on the reader just made.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
            reader.SetStreamSelection(video, true)?;
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            reader.SetCurrentMediaType(video, None, &t)?;
        }
        Ok(reader)
    }

    /// The decoded sample's picture (the part `crop` shows, even-sized) as a texture on the app's device. None
    /// when the sample isn't on the graphics chip or can't be shared.
    pub fn share(&self, sample: &IMFSample, crop: Crop, yuv: crate::render::gpu::Yuv) -> Option<CardFrame> {
        let (w, h) = (crop.w & !1, crop.h & !1);
        if w == 0 || h == 0 { return None; }
        // SAFETY: COM calls on live objects; the source texture is held while it is copied.
        unsafe {
            let buffer = sample.GetBufferByIndex(0).ok()?;
            let dxgi = buffer.cast::<IMFDXGIBuffer>().ok()?;
            let mut raw = std::ptr::null_mut();
            dxgi.GetResource(&ID3D11Texture2D::IID, &mut raw).ok()?;
            if raw.is_null() { return None; }
            let source = ID3D11Texture2D::from_raw(raw);
            // Decoded on another device (a decoder opened before the decoders moved to this chip): not shareable.
            if source.GetDevice().ok().is_none_or(|d| d.as_raw() != self.d11.as_raw()) { return None; }
            let index = dxgi.GetSubresourceIndex().ok()?;
            let target = self.target((w, h))?;
            let area = D3D11_BOX { left: crop.x & !1, top: crop.y & !1, front: 0, right: (crop.x & !1) + w,
                                   bottom: (crop.y & !1) + h, back: 1 };
            self.context.CopySubresourceRegion(&target.0, 0, 0, 0, 0, &source, index, Some(&area));
            // Wait for the copy before wgpu, on its own queue, reads the texture.
            let mut q: Option<ID3D11Query> = None;
            self.d11.CreateQuery(&D3D11_QUERY_DESC { Query: D3D11_QUERY_EVENT, MiscFlags: 0 }, Some(&mut q)).ok()?;
            let q = q?;
            self.context.End(&q);
            self.context.Flush();
            // Not waited for here: the decoder goes on with the next picture, and whoever draws this one waits
            // (`CardFrame::ready`), usually for nothing, as pictures are decoded well ahead. Waiting here made each
            // picture cost a round trip to the graphics chip, one decoder after another on the shared device.
            let copying: Arc<dyn crate::media::CardCopy> = Arc::new(Copying { query: q, context: self.context.clone(), done: AtomicBool::new(false) });
            Some(CardFrame { texture: target.1, keep: target.2, yuv, copying: Some(copying) })
        }
    }

    /// A free shared texture of this size: reused from the pool, or made.
    fn target(&self, size: (u32, u32)) -> Option<(ID3D11Texture2D, wgpu::Texture, Arc<()>)> {
        let mut pool = self.pool.lock();
        let now = std::time::Instant::now();
        for s in pool.iter_mut() {
            let held = Arc::strong_count(&s.keep) > 1;
            if held { s.free_since = None; } else if s.free_since.is_none() { s.free_since = Some(now); }
        }
        if let Some(s) = pool.iter_mut().find(|s| s.size == size && reusable(Arc::strong_count(&s.keep) > 1, s.free_since, now)) {
            s.used = now;
            s.free_since = None;
            return Some((s.d11.clone(), s.texture.clone(), s.keep.clone()));
        }
        // Too much held: let go of free ones (of other sizes) first.
        let held = |pool: &Vec<Shared>| pool.iter().map(|s| bytes(s.size)).sum::<usize>() + bytes(size);
        if held(&pool) > most_bytes() { pool.retain(|s| Arc::strong_count(&s.keep) > 1); }
        if held(&pool) > most_bytes() { return None; }
        let made = self.make(size)?;
        let out = (made.d11.clone(), made.texture.clone(), made.keep.clone());
        pool.push(made);
        trim_free(&mut pool, FREE_BUDGET);
        Some(out)
    }


    fn make(&self, size: (u32, u32)) -> Option<Shared> {
        // SAFETY: texture creation and sharing on live devices; the handle is closed once opened.
        unsafe {
            let desc = D3D11_TEXTURE2D_DESC {
                Width: size.0, Height: size.1, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 }, Usage: D3D11_USAGE_DEFAULT,
                BindFlags: D3D11_BIND_SHADER_RESOURCE.0 as u32, CPUAccessFlags: 0,
                MiscFlags: (D3D11_RESOURCE_MISC_SHARED_NTHANDLE.0 | D3D11_RESOURCE_MISC_SHARED.0) as u32,
            };
            let mut d11: Option<ID3D11Texture2D> = None;
            self.d11.CreateTexture2D(&desc, None, Some(&mut d11)).ok()?;
            let d11 = d11?;
            let handle = d11.cast::<IDXGIResource1>().ok()?.CreateSharedHandle(None, GENERIC_ALL.0, PCWSTR::null()).ok()?;
            let mut resource: Option<ID3D12Resource> = None;
            let opened = self.d12.OpenSharedHandle(handle, &mut resource);
            let _ = CloseHandle(handle);
            opened.ok()?;
            let resource = resource?;
            let extent = wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 };
            // The resource moves into wgpu as its own version's interface (one COM pointer, its reference with it).
            // That version's type can't be named here (it isn't a dependency of the app), so it is inferred.
            #[allow(clippy::missing_transmute_annotations)]
            let hal = wgpu::hal::dx12::Device::texture_from_raw(std::mem::transmute(resource), wgpu::TextureFormat::NV12,
                                                                wgpu::TextureDimension::D2, extent, 1, 1);
            let texture = self.device.create_texture_from_hal::<wgpu::hal::api::Dx12>(hal, &wgpu::TextureDescriptor {
                label: Some("decoded picture"), size: extent, mip_level_count: 1, sample_count: 1,
                dimension: wgpu::TextureDimension::D2, format: wgpu::TextureFormat::NV12,
                usage: wgpu::TextureUsages::TEXTURE_BINDING, view_formats: &[],
            });
            Some(Shared { d11, texture, size, keep: Arc::new(()), used: std::time::Instant::now(), free_since: None })
        }
    }
}

/// The graphics chip (LUID) a wgpu adapter on Direct3D 12 is.
/// How the reader's video colours are stored: the decoder's output type, else the file's own; video range and the
/// matrix for the picture's size when neither says.
pub fn yuv_of(reader: &IMFSourceReader) -> crate::render::gpu::Yuv {
    use windows::Win32::Media::MediaFoundation::*;
    let video = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
    // SAFETY: plain reads of the reader's media types.
    unsafe {
        let types: Vec<IMFMediaType> = [reader.GetCurrentMediaType(video).ok(), reader.GetNativeMediaType(video, 0).ok()]
            .into_iter().flatten().collect();
        let range = types.iter().find_map(|t| t.GetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE).ok()
            .filter(|r| *r == MFNominalRange_0_255.0 as u32 || *r == MFNominalRange_16_235.0 as u32));
        let matrix = types.iter().find_map(|t| t.GetUINT32(&MF_MT_YUV_MATRIX).ok()
            .filter(|m| *m == MFVideoTransferMatrix_BT601.0 as u32 || *m == MFVideoTransferMatrix_BT709.0 as u32));
        let height = types.iter().find_map(|t| t.GetUINT64(&MF_MT_FRAME_SIZE).ok()).map(|s| s as u32).unwrap_or(1080);
        crate::render::gpu::Yuv {
            full_range: range == Some(MFNominalRange_0_255.0 as u32),
            bt601: match matrix { Some(m) => m == MFVideoTransferMatrix_BT601.0 as u32, None => height < 720 },
        }
    }
}

fn adapter_luid(adapter: &wgpu::Adapter) -> Option<windows::Win32::Foundation::LUID> {
    use windows::Win32::Graphics::Dxgi::IDXGIAdapter3;
    // SAFETY: the hal adapter lives while `hal` does; its DXGI adapter is read through the app's version of the
    // interface (the same COM pointer), never released here.
    unsafe {
        let hal = adapter.as_hal::<wgpu::hal::api::Dx12>()?;
        let raw = &**hal.raw_adapter();
        let mine: ManuallyDrop<IDXGIAdapter3> = ManuallyDrop::new(std::mem::transmute_copy(raw));
        Some(mine.GetDesc().ok()?.AdapterLuid)
    }
}

/// Lets go of free pictures, the longest unused first, until those left free take at most `budget` bytes.
fn trim_free(pool: &mut Vec<Shared>, budget: u64) {
    let free = |s: &Shared| Arc::strong_count(&s.keep) == 1;
    let mut over = pool.iter().filter(|s| free(s)).map(Shared::bytes).sum::<u64>().saturating_sub(budget);
    if over == 0 { return; }
    let mut order: Vec<(std::time::Instant, usize)> = pool.iter().enumerate().filter(|(_, s)| free(s)).map(|(i, s)| (s.used, i)).collect();
    order.sort();
    let mut gone = vec![false; pool.len()];
    for (_, i) in order {
        if over == 0 { break; }
        over = over.saturating_sub(pool[i].bytes());
        gone[i] = true;
    }
    let mut i = 0;
    pool.retain(|_| { i += 1; !gone[i - 1] });
}

/// This process's use of the main graphics card's own memory and the budget Windows gives it, in bytes (DXGI's
/// `QueryVideoMemoryInfo` on the adapter with the most dedicated memory). Everything the app has on that card: the
/// renderer's pictures, decoded pictures, the window's. None where Windows can't say.
pub fn video_memory() -> Option<(u64, u64)> {
    use windows::Win32::Graphics::Dxgi::{CreateDXGIFactory1, IDXGIAdapter3, IDXGIFactory1, DXGI_ADAPTER_FLAG_SOFTWARE,
                                         DXGI_MEMORY_SEGMENT_GROUP_LOCAL, DXGI_QUERY_VIDEO_MEMORY_INFO};
    // SAFETY: plain DXGI queries on objects made here; every result is checked.
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1().ok()?;
        let mut best: Option<(u64, IDXGIAdapter3)> = None;
        let mut i = 0;
        while let Ok(adapter) = factory.EnumAdapters1(i) {
            i += 1;
            let Ok(desc) = adapter.GetDesc1() else { continue };
            if desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0 { continue; }
            let Ok(a3) = adapter.cast::<IDXGIAdapter3>() else { continue };
            let dedicated = desc.DedicatedVideoMemory as u64;
            if best.as_ref().is_none_or(|(d, _)| dedicated > *d) { best = Some((dedicated, a3)); }
        }
        let (_, adapter) = best?;
        let mut info = DXGI_QUERY_VIDEO_MEMORY_INFO::default();
        adapter.QueryVideoMemoryInfo(0, DXGI_MEMORY_SEGMENT_GROUP_LOCAL, &mut info).ok()?;
        Some((info.CurrentUsage, info.Budget))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn a_picture_let_go_is_reused_only_once_its_drawing_is_surely_done() {
        let now = Instant::now();
        assert!(!reusable(true, None, now));
        // Let go just now: its frame may still be drawing.
        assert!(!reusable(false, Some(now), now));
        assert!(!reusable(false, Some(now - Duration::from_millis(30)), now));
        assert!(reusable(false, Some(now - SETTLE), now));
        // Not yet seen free.
        assert!(!reusable(false, None, now));
    }
}
