//! Frames handed from the card renderer to the video encoder without leaving the graphics card.
//!
//! The renderer works on Direct3D 12 (wgpu); Media Foundation's encoders take Direct3D 11 textures. So the export
//! makes NV12 textures on a Direct3D 11 device of the same graphics chip, shared with the renderer's Direct3D 12
//! device (as media/windows/card.rs does the other way for decoding). Each frame:
//! 1. the renderer writes the frame's NV12 into a buffer of ours, laid out for a texture copy (`nv12_into`);
//! 2. a copy of ours, on the renderer's own queue (so after its work), puts it into a free shared texture's two
//!    planes, and signals a fence;
//! 3. the encoder's thread waits for the fence and gives the texture to the sink writer, which runs on the same
//!    Direct3D 11 device (through its DXGI device manager).
//!
//! A texture is reused once the file is written past its frame (the writer's statistics). The export checks the
//! first frame against the frame read back as before, and uses the read-back for the whole export when they
//! differ or anything here fails.

use super::driver::CardOutput;
use crate::render::gpu::GpuRenderer;
use parking_lot::Mutex;
use std::any::Any;
use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicI64, AtomicU8, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::core::{Interface, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, GENERIC_ALL, HANDLE, HMODULE};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_UNKNOWN, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_FORMAT_R8G8_UNORM, DXGI_FORMAT_R8_UNORM, DXGI_FORMAT_UNKNOWN, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{CreateDXGIFactory1, IDXGIAdapter, IDXGIFactory4, IDXGIResource1};
use windows::Win32::Media::MediaFoundation::{IMFDXGIDeviceManager, MFCreateDXGIDeviceManager};
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

/// Shared textures at most: enough for a hardware encoder's look-ahead.
const MOST: usize = 10;

struct Slot {
    d11: ID3D11Texture2D,
    d12: ID3D12Resource,
    /// The frame (100 ns) it holds, until the file is written past it; None: free.
    time: Option<i64>,
}

/// The command allocators the copies are recorded with, each with the fence value its last copy signals.
struct Recorder {
    list: ID3D12GraphicsCommandList,
    allocators: Vec<(ID3D12CommandAllocator, u64)>,
    next: usize,
}

pub(crate) struct CardOut {
    pub(super) d11: ID3D11Device,
    context: ID3D11DeviceContext,
    pub(super) manager: IMFDXGIDeviceManager,
    d12: ID3D12Device,
    queue: ID3D12CommandQueue,
    fence: ID3D12Fence,
    fence_value: AtomicI64,
    recorder: Mutex<Recorder>,
    size: (u32, u32),
    pitch: u32,
    chroma: u32,
    buffer_raw: ID3D12Resource,
    buffer: wgpu::Buffer,
    pool: Mutex<Vec<Slot>>,
    /// How far (100 ns) the file is written: textures of frames before it are free.
    written: AtomicI64,
    /// 0 not known yet, 1 the encoder takes these frames, 2 it doesn't.
    taken: AtomicU8,
}

// SAFETY: the Direct3D 11 device is multithread protected, Direct3D 12 objects are free-threaded, and the command
// list and the pool are behind locks.
unsafe impl Send for CardOut {}
unsafe impl Sync for CardOut {}

/// A frame in a shared texture, on its way to the encoder.
pub(crate) struct CardOutFrame {
    pub(super) texture: ID3D11Texture2D,
    fence: ID3D12Fence,
    value: u64,
}

// SAFETY: as for `CardOut`; the texture is only read by the encoder once the fence has passed.
unsafe impl Send for CardOutFrame {}

impl CardOutFrame {
    /// Waits (at most 5 s) until the copy into the texture is done. False if it didn't finish.
    pub(super) fn wait(&self) -> bool {
        // SAFETY: fence calls on a live fence; the event is ours and closed here.
        unsafe {
            if self.fence.GetCompletedValue() >= self.value { return true; }
            let Ok(event) = CreateEventW(None, false, false, PCWSTR::null()) else { return false };
            let ok = self.fence.SetEventOnCompletion(self.value, event).is_ok()
                && (self.fence.GetCompletedValue() >= self.value || WaitForSingleObject(event, 5000).0 == 0);
            let _ = CloseHandle(event);
            ok && self.fence.GetCompletedValue() >= self.value
        }
    }
}

fn align(v: u32, to: u32) -> u32 { v.div_ceil(to) * to }

impl CardOut {
    /// For frames of `size` drawn by `gpu`, when it runs on Direct3D 12 and a Direct3D 11 device with video
    /// support can be made on the same graphics chip. None otherwise.
    pub(crate) fn new(gpu: &GpuRenderer, size: (u32, u32)) -> Option<Arc<CardOut>> {
        let (w, h) = size;
        if w < 2 || h < 2 || w % 2 != 0 || h % 2 != 0 { return None; }
        let device = gpu.device();
        // SAFETY: the hal objects live while their guards do; their COM pointers are AddRef'd (cloned) under the app's
        // version of the interfaces before the guards go (as media/windows/card.rs does).
        let (d12, queue) = unsafe {
            let hal = device.as_hal::<wgpu::hal::api::Dx12>()?;
            let borrowed: ManuallyDrop<ID3D12Device> = ManuallyDrop::new(std::mem::transmute_copy(hal.raw_device()));
            let d12 = (*borrowed).clone();
            let hal_queue = gpu.queue().as_hal::<wgpu::hal::api::Dx12>()?;
            let borrowed: ManuallyDrop<ID3D12CommandQueue> = ManuallyDrop::new(std::mem::transmute_copy(hal_queue.as_raw()));
            (d12, (*borrowed).clone())
        };
        // SAFETY: plain Direct3D and Media Foundation set-up on objects made here; every result is checked.
        unsafe {
            // The Direct3D 11 device on the renderer's graphics chip (a laptop has two).
            let luid = d12.GetAdapterLuid();
            let factory: IDXGIFactory4 = CreateDXGIFactory1().ok()?;
            let adapter: IDXGIAdapter = factory.EnumAdapterByLuid(luid).ok()?;
            let mut d11 = None;
            let mut context = None;
            D3D11CreateDevice(&adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(),
                              D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                              Some(&[D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0]), D3D11_SDK_VERSION,
                              Some(&mut d11), None, Some(&mut context)).ok()?;
            let (d11, context): (ID3D11Device, ID3D11DeviceContext) = (d11?, context?);
            // The encoder uses the device from its own threads.
            let _ = d11.cast::<ID3D11Multithread>().ok()?.SetMultithreadProtected(true);
            let (mut token, mut manager) = (0u32, None);
            MFCreateDXGIDeviceManager(&mut token, &mut manager).ok()?;
            let manager: IMFDXGIDeviceManager = manager?;
            manager.ResetDevice(&d11, token).ok()?;

            let fence: ID3D12Fence = d12.CreateFence(0, D3D12_FENCE_FLAG_NONE).ok()?;
            let mut allocators = vec![];
            for _ in 0..3 {
                allocators.push((d12.CreateCommandAllocator::<ID3D12CommandAllocator>(D3D12_COMMAND_LIST_TYPE_DIRECT).ok()?, 0));
            }
            let list: ID3D12GraphicsCommandList = d12.CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, &allocators[0].0, None).ok()?;
            list.Close().ok()?;

            // The buffer the renderer writes into: rows 256 bytes apart, the colour plane at a 512-byte boundary.
            let pitch = align(w, D3D12_TEXTURE_DATA_PITCH_ALIGNMENT);
            let chroma = align(pitch * h, D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT);
            let bytes = align(chroma + pitch * (h / 2), 4) as u64;
            let heap = D3D12_HEAP_PROPERTIES { Type: D3D12_HEAP_TYPE_DEFAULT, ..Default::default() };
            let desc = D3D12_RESOURCE_DESC {
                Dimension: D3D12_RESOURCE_DIMENSION_BUFFER, Alignment: 0, Width: bytes, Height: 1, DepthOrArraySize: 1,
                MipLevels: 1, Format: DXGI_FORMAT_UNKNOWN, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Layout: D3D12_TEXTURE_LAYOUT_ROW_MAJOR, Flags: D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
            };
            let mut raw: Option<ID3D12Resource> = None;
            d12.CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc, D3D12_RESOURCE_STATE_COMMON, None, &mut raw).ok()?;
            let buffer_raw = raw?;
            // The resource goes into wgpu as its own version's interface (its reference with it), as in card.rs.
            #[allow(clippy::missing_transmute_annotations)]
            let hal = wgpu::hal::dx12::Device::buffer_from_raw(std::mem::transmute(buffer_raw.clone()), bytes);
            let buffer = device.create_buffer_from_hal::<wgpu::hal::api::Dx12>(hal, &wgpu::BufferDescriptor {
                label: Some("export nv12 for the encoder"), size: bytes,
                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC, mapped_at_creation: false,
            });
            Some(Arc::new(CardOut {
                d11, context, manager, d12, queue, fence, fence_value: AtomicI64::new(0),
                recorder: Mutex::new(Recorder { list, allocators, next: 0 }), size, pitch, chroma, buffer_raw, buffer,
                pool: Mutex::new(vec![]), written: AtomicI64::new(i64::MIN), taken: AtomicU8::new(0),
            }))
        }
    }

    /// The encoder took (or refused) the frames: said by the writer once it has started.
    pub(super) fn set_taken(&self, yes: bool) { self.taken.store(if yes { 1 } else { 2 }, Ordering::SeqCst); }

    /// The file is written up to this time (100 ns): textures of frames before it are free.
    pub(super) fn set_written(&self, time: i64) { self.written.fetch_max(time, Ordering::SeqCst); }

    /// A shared NV12 texture of the frame's size: made on Direct3D 11, opened in Direct3D 12.
    fn make_slot(&self) -> Option<Slot> {
        // SAFETY: texture creation and sharing on live devices; the handle is closed once opened.
        unsafe {
            let desc = D3D11_TEXTURE2D_DESC {
                Width: self.size.0, Height: self.size.1, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 }, Usage: D3D11_USAGE_DEFAULT,
                BindFlags: D3D11_BIND_SHADER_RESOURCE.0 as u32, CPUAccessFlags: 0,
                MiscFlags: (D3D11_RESOURCE_MISC_SHARED_NTHANDLE.0 | D3D11_RESOURCE_MISC_SHARED.0) as u32,
            };
            let mut d11: Option<ID3D11Texture2D> = None;
            self.d11.CreateTexture2D(&desc, None, Some(&mut d11)).ok()?;
            let d11 = d11?;
            let handle: HANDLE = d11.cast::<IDXGIResource1>().ok()?.CreateSharedHandle(None, GENERIC_ALL.0, PCWSTR::null()).ok()?;
            let mut d12: Option<ID3D12Resource> = None;
            let opened = self.d12.OpenSharedHandle(handle, &mut d12);
            let _ = CloseHandle(handle);
            opened.ok()?;
            Some(Slot { d11, d12: d12?, time: None })
        }
    }

    /// A free texture's index for the frame at `time`: one the file is written past, or a new one; else it waits
    /// (at most 2 s) for the encoder to get on.
    fn free_slot(&self, time: i64) -> Option<usize> {
        let until = Instant::now() + Duration::from_secs(2);
        loop {
            {
                let mut pool = self.pool.lock();
                let written = self.written.load(Ordering::SeqCst);
                if let Some(i) = pool.iter().position(|s| s.time.is_none_or(|t| t < written)) {
                    pool[i].time = Some(time);
                    return Some(i);
                }
                if pool.len() < MOST {
                    let mut slot = self.make_slot()?;
                    slot.time = Some(time);
                    pool.push(slot);
                    return Some(pool.len() - 1);
                }
            }
            if Instant::now() > until { return None; }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    /// Records and sends the copy of the buffer into texture `i`, after everything the renderer sent; the fence
    /// value that says it is done.
    fn copy_into(&self, i: usize) -> Option<u64> {
        let target = self.pool.lock()[i].d12.clone();
        let mut r = self.recorder.lock();
        let value = self.fence_value.fetch_add(1, Ordering::SeqCst) as u64 + 1;
        let k = r.next;
        r.next = (r.next + 1) % r.allocators.len();
        // SAFETY: the allocator is reset only once the copy last recorded with it is done (its fence value);
        // every resource named lives past the copy (the pool and the buffer are ours, released after the export).
        unsafe {
            let (allocator, last) = r.allocators[k].clone();
            if self.fence.GetCompletedValue() < last {
                let frame = CardOutFrame { texture: self.pool.lock()[i].d11.clone(), fence: self.fence.clone(), value: last };
                if !frame.wait() { return None; }
            }
            allocator.Reset().ok()?;
            r.list.Reset(&allocator, None).ok()?;
            let barrier = |before, after| D3D12_RESOURCE_BARRIER {
                Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
                Anonymous: D3D12_RESOURCE_BARRIER_0 { Transition: ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                    pResource: ManuallyDrop::new(Some(target.clone())), Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                    StateBefore: before, StateAfter: after,
                }) },
            };
            let mut to_copy = [barrier(D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_STATE_COPY_DEST)];
            r.list.ResourceBarrier(&to_copy);
            let (w, h) = self.size;
            let planes = [(0u32, 0u64, DXGI_FORMAT_R8_UNORM, w, h), (1, self.chroma as u64, DXGI_FORMAT_R8G8_UNORM, w / 2, h / 2)];
            for (sub, offset, format, pw, ph) in planes {
                let mut dst = D3D12_TEXTURE_COPY_LOCATION {
                    pResource: ManuallyDrop::new(Some(target.clone())), Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
                    Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: sub },
                };
                let mut src = D3D12_TEXTURE_COPY_LOCATION {
                    pResource: ManuallyDrop::new(Some(self.buffer_raw.clone())), Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                    Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT {
                        Offset: offset,
                        Footprint: D3D12_SUBRESOURCE_FOOTPRINT { Format: format, Width: pw, Height: ph, Depth: 1, RowPitch: self.pitch },
                    } },
                };
                r.list.CopyTextureRegion(&dst, 0, 0, 0, &src, None);
                ManuallyDrop::drop(&mut dst.pResource);
                ManuallyDrop::drop(&mut src.pResource);
            }
            let mut to_common = [barrier(D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COMMON)];
            r.list.ResourceBarrier(&to_common);
            for b in to_copy.iter_mut().chain(to_common.iter_mut()) {
                let mut t = ManuallyDrop::take(&mut b.Anonymous.Transition);
                ManuallyDrop::drop(&mut t.pResource);
            }
            r.list.Close().ok()?;
            let list: ID3D12CommandList = r.list.cast().ok()?;
            self.queue.ExecuteCommandLists(&[Some(list)]);
            self.queue.Signal(&self.fence, value).ok()?;
            r.allocators[k].1 = value;
        }
        Some(value)
    }

    /// The texture's frame as tight NV12 (both planes, rows `width` bytes), read through a staging copy, for
    /// the check of the first frame.
    fn read_back(&self, texture: &ID3D11Texture2D) -> Option<Vec<u8>> {
        let (w, h) = (self.size.0 as usize, self.size.1 as usize);
        // SAFETY: a staging texture of ours, mapped only while its rows are copied out.
        unsafe {
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            desc.MiscFlags = 0;
            let mut staging: Option<ID3D11Texture2D> = None;
            self.d11.CreateTexture2D(&desc, None, Some(&mut staging)).ok()?;
            let staging = staging?;
            self.context.CopyResource(&staging, texture);
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped)).ok()?;
            let pitch = mapped.RowPitch as usize;
            let base = mapped.pData as *const u8;
            let mut out = Vec::with_capacity(w * h * 3 / 2);
            if !base.is_null() && pitch >= w {
                // The colour plane follows the brightness plane's rows.
                for y in 0..h { out.extend_from_slice(std::slice::from_raw_parts(base.add(y * pitch), w)); }
                for y in 0..h / 2 { out.extend_from_slice(std::slice::from_raw_parts(base.add((h + y) * pitch), w)); }
            }
            self.context.Unmap(&staging, 0);
            (out.len() == w * h * 3 / 2).then_some(out)
        }
    }
}

impl CardOutput for CardOut {
    fn taken(&self) -> Option<bool> {
        match self.taken.load(Ordering::SeqCst) { 1 => Some(true), 2 => Some(false), _ => None }
    }

    fn draw_into(&self, gpu: &mut GpuRenderer, frame: &wgpu::Texture) {
        gpu.nv12_into(frame, &self.buffer, self.pitch, self.chroma);
    }

    fn frame(&self, time: i64) -> Option<Box<dyn Any + Send>> {
        let i = self.free_slot(time)?;
        let value = match self.copy_into(i) {
            Some(v) => v,
            None => { self.pool.lock()[i].time = None; return None; }
        };
        let texture = self.pool.lock()[i].d11.clone();
        Some(Box::new(CardOutFrame { texture, fence: self.fence.clone(), value }))
    }

    fn read_back(&self, frame: &(dyn Any + Send)) -> Option<Vec<u8>> {
        let frame = frame.downcast_ref::<CardOutFrame>()?;
        if !frame.wait() { return None; }
        self.read_back(&frame.texture)
    }

    fn as_any(&self) -> &dyn Any { self }
}
