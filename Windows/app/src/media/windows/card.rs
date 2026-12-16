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
}

impl Shared {
    fn bytes(&self) -> u64 { self.size.0 as u64 * self.size.1 as u64 * 3 / 2 }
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

/// Pictures kept on the card at most (each a decoded picture held by the cache or being drawn).
const MOST: usize = 48;
/// Bytes of free (unheld) pictures kept for reuse at most: about 20 4K pictures. Held ones (in the frame cache,
/// which has its own budget, or being drawn) aren't counted against it.
const FREE_BUDGET: u64 = 256 << 20;

impl CardShare {
    /// For `device` when it is Direct3D 12 on the same graphics chip as the decoders and takes NV12 textures.
    pub fn new(device: &wgpu::Device) -> Option<CardShare> {
        if !device.features().contains(wgpu::Features::TEXTURE_FORMAT_NV12) { return None; }
        let d11 = super::com::gpu_device()?;
        // SAFETY: the hal device lives while `hal` does; its D3D12 device is AddRef'd (cloned) before use.
        let d12 = unsafe {
            let hal = device.as_hal::<wgpu::hal::api::Dx12>()?;
            // The same COM pointer under the app's version of the interface; not released here (ManuallyDrop),
            // the clone holds its own reference.
            let borrowed: ManuallyDrop<ID3D12Device> = ManuallyDrop::new(std::mem::transmute_copy(hal.raw_device()));
            (*borrowed).clone()
        };
        // SAFETY: plain queries on live devices.
        unsafe {
            let adapter = d11.cast::<IDXGIDevice>().ok()?.GetAdapter().ok()?;
            let a = adapter.GetDesc().ok()?.AdapterLuid;
            let b = d12.GetAdapterLuid();
            if (a.LowPart, a.HighPart) != (b.LowPart, b.HighPart) { return None; }
            let context = d11.GetImmediateContext().ok()?;
            Some(CardShare { d11, context, d12, device: device.clone(), pool: Mutex::new(vec![]) })
        }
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
    pub fn share(&self, sample: &IMFSample, crop: Crop) -> Option<CardFrame> {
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
            let started = std::time::Instant::now();
            loop {
                let mut done = BOOL(0);
                let ok = self.context.GetData(&q, Some(&mut done as *mut BOOL as *mut _), std::mem::size_of::<BOOL>() as u32, 0);
                if ok.is_ok() && done.as_bool() { break; }
                if started.elapsed() > std::time::Duration::from_millis(500) { return None; }
                std::thread::yield_now();
            }
            Some(CardFrame { texture: target.1, keep: target.2 })
        }
    }

    /// A free shared texture of this size: reused from the pool, or made.
    fn target(&self, size: (u32, u32)) -> Option<(ID3D11Texture2D, wgpu::Texture, Arc<()>)> {
        let mut pool = self.pool.lock();
        if let Some(s) = pool.iter_mut().find(|s| s.size == size && Arc::strong_count(&s.keep) == 1) {
            s.used = std::time::Instant::now();
            return Some((s.d11.clone(), s.texture.clone(), s.keep.clone()));
        }
        // Too many held: let go of free ones of other sizes first.
        if pool.len() >= MOST { pool.retain(|s| Arc::strong_count(&s.keep) > 1); }
        if pool.len() >= MOST { return None; }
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
            Some(Shared { d11, texture, size, keep: Arc::new(()), used: std::time::Instant::now() })
        }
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
