//! The machinery under the GPU renderer: one shader module of compute passes, a pool of working textures, and a
//! list of passes recorded while a frame is worked out and sent to the graphics card in one go (`flush`). Each pass
//! reads up to two pictures and writes a third; the numbers it needs go in a small block of parameters, and longer
//! tables (curves, masks, random numbers) in one buffer shared by the whole batch.

use super::super::lut::{CubeLut, LutKind};
use std::collections::HashMap;
use std::sync::Arc;

/// The working pictures' format: linear light needs more than 8 bits, and half floats are half the memory
/// traffic of full ones (the renderer is limited by memory, not arithmetic).
pub const WORK: wgpu::TextureFormat = wgpu::TextureFormat::Rgba16Float;

/// Parameters per pass: 64 numbers (`Params` in the shaders). Uniform blocks are bound at multiples of 256 bytes.
pub const PARAMS: usize = 64;
const PARAMS_STRIDE: u64 = 256;

/// A frame on its way back from the card (`Engine::nv12_start`).
pub struct PendingRead {
    staging: wgpu::Buffer,
    bytes: usize,
    submission: wgpu::SubmissionIndex,
}

/// A picture in the pool.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Tex(pub u32);

/// A 3D table on the card.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Lut3(pub u32);

/// A pass's numbers, written in the order the shader reads them.
#[derive(Clone, Copy)]
pub struct Params(pub [f32; PARAMS]);

impl Params {
    pub fn new() -> Params { Params([0.0; PARAMS]) }
    pub fn f(mut self, i: usize, v: f32) -> Params { self.0[i] = v; self }
    pub fn u(mut self, i: usize, v: u32) -> Params { self.0[i] = f32::from_bits(v); self }
    pub fn i(mut self, i: usize, v: i32) -> Params { self.0[i] = f32::from_bits(v as u32); self }
    pub fn b(self, i: usize, v: bool) -> Params { self.u(i, v as u32) }
}

struct Slot {
    texture: wgpu::Texture,
    view: wgpu::TextureView,
    size: (u32, u32),
    format: wgpu::TextureFormat,
    in_use: bool,
    /// Written by the queue (an upload): not reused until the batch has been sent, because the queue writes
    /// before any pass of the batch runs.
    held: bool,
    /// Frames since it was last used: pictures nobody wants any more are let go.
    idle: u32,
    /// Someone else's (a decoder's): let go after the batch.
    borrowed: bool,
    /// Used by a pass of the batch being recorded: an upload can't take it, since the queue writes before any
    /// pass runs.
    touched: bool,
}

enum Op {
    Pass { entry: &'static str, a: Option<Tex>, b: Option<Tex>, c: Option<Tex>, dst: Tex, params: u32, l0: Option<Lut3>,
           l1: Option<Lut3> },
    Copy { src: Tex, dst: Tex },
}

pub struct Engine {
    pub device: wgpu::Device,
    pub queue: wgpu::Queue,
    module: wgpu::ShaderModule,
    layout: wgpu::BindGroupLayout,
    pipeline_layout: wgpu::PipelineLayout,
    out_module: wgpu::ShaderModule,
    /// The scopes' counting (shaders/scopes.wgsl), made the first time scopes are asked for.
    scope_module: Option<wgpu::ShaderModule>,
    out_layout: wgpu::BindGroupLayout,
    out_pipeline_layout: wgpu::PipelineLayout,
    pipelines: HashMap<&'static str, wgpu::ComputePipeline>,
    /// Pipelines compiled on another thread after start-up, so the first frame with a blur or a wipe doesn't wait.
    compiled: Option<std::sync::mpsc::Receiver<(&'static str, wgpu::ComputePipeline)>>,
    slots: Vec<Option<Slot>>,
    luts: Vec<(wgpu::Texture, wgpu::TextureView)>,
    /// By the table's address; the table is kept so the address stays its own.
    lut_ids: HashMap<usize, (Arc<CubeLut>, Lut3)>,
    dummy2d: wgpu::TextureView,
    dummy3d: wgpu::TextureView,
    dummy8: wgpu::TextureView,
    dummy_words: wgpu::Buffer,
    /// The NV12 pass's output, kept for the next frame of the same size (the queue runs in order, so the next
    /// frame's pass writes it only after this one's copy has read it).
    nv12_words: Option<wgpu::Buffer>,
    /// The preview's shortcuts (`GpuRenderer::shrink_before_effects`): large blurs on a smaller picture.
    pub fast: bool,
    /// Read-back buffers no longer waited on, for reuse.
    staging: Vec<wgpu::Buffer>,
    ops: Vec<Op>,
    params: Vec<Params>,
    pub data: Vec<f32>,
    params_buf: Option<wgpu::Buffer>,
    data_buf: Option<wgpu::Buffer>,
}

/// Bytes of working pictures kept idle between frames at most (in use ones aside): what a few 4K layers need.
const IDLE_BUDGET: u64 = 512 << 20;

fn slot_bytes(s: &Slot) -> u64 {
    let per = match s.format {
        wgpu::TextureFormat::Rgba16Float | wgpu::TextureFormat::Rgba16Unorm => 8, wgpu::TextureFormat::Rgba32Float => 16,
        wgpu::TextureFormat::R8Unorm => 1, wgpu::TextureFormat::Rg8Unorm | wgpu::TextureFormat::R16Unorm => 2, _ => 4,
    };
    s.size.0 as u64 * s.size.1 as u64 * per
}

/// Every pass, for `warm_up` and the background compile.
const ENTRIES: [&str; 59] = [
    "in_rgba8", "in_rgba16", "in_nv12", "copy", "scale", "gauss", "box_blur", "comb_line", "comb_zoom", "spin", "grow", "bloom", "sharpen",
    "vignette", "chroma_key", "grain", "pixelate", "warp", "rgb_split", "glitch", "rgb_apart", "vhs", "flash", "whiten",
    "mirror", "kaleidoscope", "lens", "posterize", "invert", "letterbox", "crop", "pad", "colourise", "outline_under",
    "outline_over", "hdr_in", "colour", "mask_cut", "mask_redact", "subject_stretch", "subject_mix", "grade_vignette", "grade_detail", "enlarge", "nv12_pitched", "halve", "place", "light_leak", "luma_fade", "finish",
    "blend", "fill", "encode", "nv12", "p010", "rg_down", "rg_scale", "rg_up", "rg_compose",
];

const SHADERS: [&str; 2] = [include_str!("shaders/common.wgsl"), include_str!("shaders/passes.wgsl")];

impl Engine {
    /// Compiles the shaders. An error when this card can't run them (no compute shaders, as on old OpenGL).
    pub fn new(device: wgpu::Device, queue: wgpu::Queue) -> Result<Engine, String> {
        trace(|| "compiling the shaders".into());
        device.push_error_scope(wgpu::ErrorFilter::Validation);
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("render passes"),
            source: wgpu::ShaderSource::Wgsl(SHADERS.concat().into()),
        });
        let out_module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("render output"),
            source: wgpu::ShaderSource::Wgsl(include_str!("shaders/output.wgsl").into()),
        });
        use wgpu::{BindGroupLayoutEntry as E, BindingType as T, ShaderStages};
        let entry = |binding, ty| E { binding, visibility: ShaderStages::COMPUTE, ty, count: None };
        let uniform = T::Buffer { ty: wgpu::BufferBindingType::Uniform, has_dynamic_offset: false, min_binding_size: None };
        let tex = |dim| T::Texture { sample_type: wgpu::TextureSampleType::Float { filterable: false }, view_dimension: dim,
                                      multisampled: false };
        let storage_tex = |format| T::StorageTexture { access: wgpu::StorageTextureAccess::WriteOnly, format,
                                                         view_dimension: wgpu::TextureViewDimension::D2 };
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("render passes"),
            entries: &[
                entry(0, uniform),
                entry(1, tex(wgpu::TextureViewDimension::D2)),
                entry(2, tex(wgpu::TextureViewDimension::D2)),
                entry(3, storage_tex(WORK)),
                entry(4, T::Buffer { ty: wgpu::BufferBindingType::Storage { read_only: true }, has_dynamic_offset: false,
                                     min_binding_size: None }),
                entry(5, tex(wgpu::TextureViewDimension::D3)),
                entry(6, tex(wgpu::TextureViewDimension::D3)),
                entry(7, tex(wgpu::TextureViewDimension::D2)),
            ],
        });
        let out_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("render output"),
            entries: &[
                entry(0, uniform),
                entry(1, tex(wgpu::TextureViewDimension::D2)),
                entry(2, storage_tex(wgpu::TextureFormat::Rgba8Unorm)),
                entry(3, T::Buffer { ty: wgpu::BufferBindingType::Storage { read_only: false }, has_dynamic_offset: false,
                                     min_binding_size: None }),
            ],
        });
        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("render passes"), bind_group_layouts: &[&layout], push_constant_ranges: &[],
        });
        let out_pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("render output"), bind_group_layouts: &[&out_layout], push_constant_ranges: &[],
        });
        let texture = |dim, size: wgpu::Extent3d, format, usage| {
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some("render placeholder"), size, mip_level_count: 1, sample_count: 1, dimension: dim, format,
                usage, view_formats: &[],
            }).create_view(&Default::default())
        };
        let one = wgpu::Extent3d { width: 1, height: 1, depth_or_array_layers: 1 };
        let dummy2d = texture(wgpu::TextureDimension::D2, one, WORK, wgpu::TextureUsages::TEXTURE_BINDING);
        let dummy3d = texture(wgpu::TextureDimension::D3, one, wgpu::TextureFormat::Rgba32Float, wgpu::TextureUsages::TEXTURE_BINDING);
        let dummy8 = texture(wgpu::TextureDimension::D2, one, wgpu::TextureFormat::Rgba8Unorm, wgpu::TextureUsages::STORAGE_BINDING);
        let dummy_words = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render placeholder"), size: 16, usage: wgpu::BufferUsages::STORAGE, mapped_at_creation: false,
        });
        let mut engine = Engine {
            device, queue, module, layout, pipeline_layout, out_module, scope_module: None, out_layout, out_pipeline_layout,
            pipelines: HashMap::new(), compiled: None, slots: vec![], luts: vec![], lut_ids: HashMap::new(), dummy2d, dummy3d, dummy8,
            dummy_words, nv12_words: None, fast: false, staging: vec![], ops: vec![], params: vec![], data: vec![], params_buf: None, data_buf: None,
        };
        // The passes every frame uses, made now so a card that can't run them is found out here.
        for entry in ["in_rgba8", "copy", "colour", "place", "blend", "fill", "finish"] { engine.pipeline(entry); }
        engine.pipeline("encode");
        let error = pollster_free_wait(engine.device.pop_error_scope());
        if let Some(e) = error { return Err(format!("The graphics card can't run the picture renderer: {e}")); }
        // Tests keep one card busy with many renderers in turn; a compile thread each would only slow them.
        if !cfg!(test) { engine.compile_the_rest(); }
        Ok(engine)
    }

    /// Starts compiling every pipeline not made yet on a thread of its own. A pass needed before its pipeline arrives
    /// compiles it here as before; the thread's copy is then dropped.
    pub fn compile_the_rest(&mut self) {
        let (send, receive) = std::sync::mpsc::channel();
        let missing: Vec<&'static str> = ENTRIES.into_iter().filter(|e| !self.pipelines.contains_key(e)).collect();
        let (device, module, layout) = (self.device.clone(), self.module.clone(), self.pipeline_layout.clone());
        let (out_module, out_layout) = (self.out_module.clone(), self.out_pipeline_layout.clone());
        let started = std::thread::Builder::new().name("render pipelines".into()).spawn(move || {
            for entry in missing {
                let output = matches!(entry, "encode" | "nv12" | "p010" | "nv12_pitched");
                let (module, layout) = if output { (&out_module, &out_layout) } else { (&module, &layout) };
                let p = make_pipeline(&device, module, layout, entry);
                if send.send((entry, p)).is_err() { return; }
            }
        });
        if started.is_ok() { self.compiled = Some(receive); }
    }

    fn pipeline(&mut self, entry: &'static str) -> &wgpu::ComputePipeline {
        if entry == "scopes" && self.scope_module.is_none() {
            self.scope_module = Some(self.device.create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("render scopes"), source: wgpu::ShaderSource::Wgsl(include_str!("shaders/scopes.wgsl").into()),
            }));
        }
        let output = matches!(entry, "encode" | "nv12" | "p010" | "nv12_pitched");
        let (module, layout) = match (entry, &self.scope_module) {
            ("scopes", Some(m)) => (m, &self.out_pipeline_layout),
            _ if output => (&self.out_module, &self.out_pipeline_layout),
            _ => (&self.module, &self.pipeline_layout),
        };
        if let Some(compiled) = &self.compiled {
            for (name, p) in compiled.try_iter() { self.pipelines.entry(name).or_insert(p); }
        }
        let device = &self.device;
        self.pipelines.entry(entry).or_insert_with(|| make_pipeline(device, module, layout, entry))
    }

    // MARK: Pictures

    /// A picture of this size to write into, from the pool.
    pub fn acquire(&mut self, size: (u32, u32)) -> Tex { self.acquire_format(size, WORK) }

    pub fn acquire_format(&mut self, size: (u32, u32), format: wgpu::TextureFormat) -> Tex {
        self.acquire_from_pool(size, format, false)
    }

    fn acquire_from_pool(&mut self, size: (u32, u32), format: wgpu::TextureFormat, untouched: bool) -> Tex {
        let size = (size.0.max(1), size.1.max(1));
        let free = |s: &Slot| !s.in_use && !s.held && s.size == size && s.format == format && !(untouched && s.touched);
        if let Some(i) = self.slots.iter().position(|s| s.as_ref().is_some_and(free)) {
            let s = self.slots[i].as_mut().expect("found above");
            s.in_use = true;
            s.touched = true;
            s.idle = 0;
            return Tex(i as u32);
        }
        let mut usage = wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::COPY_SRC;
        if format == WORK || format == wgpu::TextureFormat::Rgba8Unorm { usage |= wgpu::TextureUsages::STORAGE_BINDING; }
        let texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("render picture"),
            size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
            mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2, format, usage, view_formats: &[],
        });
        let view = texture.create_view(&Default::default());
        let slot = Slot { texture, view, size, format, in_use: true, held: false, idle: 0, borrowed: false, touched: true };
        // A free place in the list first, so ids stay small.
        self.put(slot)
    }

    fn put(&mut self, slot: Slot) -> Tex {
        if let Some(i) = self.slots.iter().position(Option::is_none) {
            self.slots[i] = Some(slot);
            return Tex(i as u32);
        }
        self.slots.push(Some(slot));
        Tex(self.slots.len() as u32 - 1)
    }

    fn slot(&self, t: Tex) -> &Slot { self.slots[t.0 as usize].as_ref().expect("a picture in use") }
    fn slot_mut(&mut self, t: Tex) -> &mut Slot { self.slots[t.0 as usize].as_mut().expect("a picture in use") }

    /// Back to the pool: later passes of the batch may write into it.
    pub fn release(&mut self, t: Tex) { self.slot_mut(t).in_use = false; }

    pub fn size(&self, t: Tex) -> (u32, u32) { self.slot(t).size }

    pub fn texture(&self, t: Tex) -> &wgpu::Texture { &self.slot(t).texture }

    pub fn view(&self, t: Tex) -> &wgpu::TextureView { &self.slot(t).view }

    /// Bytes into a new picture of `format` (rows of `bytes_per_row`), by the queue.
    pub fn upload(&mut self, size: (u32, u32), format: wgpu::TextureFormat, bytes: &[u8], bytes_per_row: u32) -> Tex {
        let t = self.acquire_from_pool(size, format, true);
        self.slot_mut(t).held = true;
        self.queue.write_texture(
            wgpu::TexelCopyTextureInfo { texture: self.texture(t), mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
            bytes,
            wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(bytes_per_row), rows_per_image: Some(size.1) },
            wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
        );
        t
    }

    /// A texture someone else made (a decoder's) for this batch; it isn't kept.
    pub fn borrow(&mut self, texture: &wgpu::Texture, view: &wgpu::TextureView) -> Tex {
        let slot = Slot { texture: texture.clone(), view: view.clone(), size: (texture.width(), texture.height()),
                          format: texture.format(), in_use: true, held: true, idle: 0, borrowed: true, touched: true };
        self.put(slot)
    }

    /// A 3D table on the card, made once per table.
    pub fn lut(&mut self, table: &Arc<CubeLut>) -> Option<Lut3> {
        if table.kind != LutKind::ThreeD || table.size < 2 { return None; }
        let key = Arc::as_ptr(table) as usize;
        if let Some((_, id)) = self.lut_ids.get(&key) { return Some(*id); }
        let n = table.size as u32;
        let texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("render look"),
            size: wgpu::Extent3d { width: n, height: n, depth_or_array_layers: n },
            mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D3,
            format: wgpu::TextureFormat::Rgba32Float,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST, view_formats: &[],
        });
        // The file's order (red fastest, then green, then blue) is the texture's (x, then y, then z).
        let mut rgba = Vec::with_capacity(table.values.len() / 3 * 16);
        for c in table.values.chunks_exact(3) {
            for v in [c[0], c[1], c[2], 1.0] { rgba.extend_from_slice(&v.to_le_bytes()); }
        }
        self.queue.write_texture(
            wgpu::TexelCopyTextureInfo { texture: &texture, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
            &rgba,
            wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(n * 16), rows_per_image: Some(n) },
            wgpu::Extent3d { width: n, height: n, depth_or_array_layers: n },
        );
        let view = texture.create_view(&Default::default());
        let id = Lut3(self.luts.len() as u32);
        self.luts.push((texture, view));
        self.lut_ids.insert(key, (table.clone(), id));
        Some(id)
    }

    // MARK: Passes

    /// Numbers into the batch's shared table; where they start.
    pub fn push_data(&mut self, values: &[f32]) -> u32 {
        let start = self.data.len() as u32;
        self.data.extend_from_slice(values);
        start
    }

    /// A pass that writes `dst` (its whole size) from `a` and `b`.
    pub fn pass(&mut self, entry: &'static str, a: Option<Tex>, b: Option<Tex>, dst: Tex, params: Params) {
        self.pass_luts(entry, a, b, dst, params, None, None)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn pass_luts(&mut self, entry: &'static str, a: Option<Tex>, b: Option<Tex>, dst: Tex, params: Params,
                     l0: Option<Lut3>, l1: Option<Lut3>) {
        self.params.push(params);
        self.ops.push(Op::Pass { entry, a, b, c: None, dst, params: self.params.len() as u32 - 1, l0, l1 });
    }

    /// A pass reading three pictures.
    pub fn pass3(&mut self, entry: &'static str, a: Tex, b: Tex, c: Option<Tex>, dst: Tex, params: Params) {
        self.params.push(params);
        self.ops.push(Op::Pass { entry, a: Some(a), b: Some(b), c, dst, params: self.params.len() as u32 - 1, l0: None, l1: None });
    }

    /// A pass making a new picture of `size` from `a`, `b`.
    pub fn run(&mut self, entry: &'static str, a: Option<Tex>, b: Option<Tex>, size: (u32, u32), params: Params) -> Tex {
        let dst = self.acquire(size);
        self.pass(entry, a, b, dst, params);
        dst
    }

    /// `run` on `a`, which is then given back to the pool.
    pub fn then(&mut self, entry: &'static str, a: Tex, params: Params) -> Tex {
        let out = self.run(entry, Some(a), None, self.size(a), params);
        self.release(a);
        out
    }

    pub fn copy(&mut self, src: Tex, dst: Tex) { self.ops.push(Op::Copy { src, dst }); }

    /// Sends everything recorded to the card.
    pub fn flush(&mut self) {
        if self.ops.is_empty() { return; }
        // The batch's numbers.
        let need = (self.params.len().max(1) as u64) * PARAMS_STRIDE;
        if self.params_buf.as_ref().is_none_or(|b| b.size() < need) {
            self.params_buf = Some(self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("render parameters"), size: need.next_power_of_two().max(4096),
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
            }));
        }
        let mut bytes = vec![0u8; self.params.len() * PARAMS_STRIDE as usize];
        for (i, p) in self.params.iter().enumerate() {
            for (k, v) in p.0.iter().enumerate() {
                bytes[i * PARAMS_STRIDE as usize + k * 4..][..4].copy_from_slice(&v.to_le_bytes());
            }
        }
        let params_buf = self.params_buf.clone().expect("made above");
        self.queue.write_buffer(&params_buf, 0, &bytes);
        if self.data.is_empty() { self.data.push(0.0); }
        let data_need = (self.data.len() * 4) as u64;
        if self.data_buf.as_ref().is_none_or(|b| b.size() < data_need) {
            self.data_buf = Some(self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("render tables"), size: data_need.next_power_of_two().max(4096),
                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
            }));
        }
        let data_buf = self.data_buf.clone().expect("made above");
        let data: Vec<u8> = self.data.iter().flat_map(|v| v.to_le_bytes()).collect();
        self.queue.write_buffer(&data_buf, 0, &data);

        let mut encoder = self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("render frame") });
        let ops = std::mem::take(&mut self.ops);
        for op in &ops {
            match *op {
                Op::Copy { src, dst } => {
                    let (w, h) = self.size(src);
                    encoder.copy_texture_to_texture(self.texture(src).as_image_copy(), self.texture(dst).as_image_copy(),
                                                    wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 });
                }
                Op::Pass { entry, a, b, c, dst, params, l0, l1 } => {
                    self.pipeline(entry);
                    let view = |t: Option<Tex>| t.map_or(&self.dummy2d, |t| self.view(t));
                    let lut = |l: Option<Lut3>| l.map_or(&self.dummy3d, |l| &self.luts[l.0 as usize].1);
                    let uniform = wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                        buffer: &params_buf, offset: params as u64 * PARAMS_STRIDE, size: wgpu::BufferSize::new(PARAMS as u64 * 4),
                    });
                    let bind = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
                        label: None, layout: &self.layout,
                        entries: &[
                            wgpu::BindGroupEntry { binding: 0, resource: uniform },
                            wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(view(a)) },
                            wgpu::BindGroupEntry { binding: 2, resource: wgpu::BindingResource::TextureView(view(b)) },
                            wgpu::BindGroupEntry { binding: 3, resource: wgpu::BindingResource::TextureView(self.view(dst)) },
                            wgpu::BindGroupEntry { binding: 4, resource: data_buf.as_entire_binding() },
                            wgpu::BindGroupEntry { binding: 5, resource: wgpu::BindingResource::TextureView(lut(l0)) },
                            wgpu::BindGroupEntry { binding: 6, resource: wgpu::BindingResource::TextureView(lut(l1)) },
                            wgpu::BindGroupEntry { binding: 7, resource: wgpu::BindingResource::TextureView(view(c)) },
                        ],
                    });
                    let (w, h) = self.size(dst);
                    let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some(entry), timestamp_writes: None });
                    pass.set_pipeline(&self.pipelines[entry]);
                    pass.set_bind_group(0, &bind, &[]);
                    pass.dispatch_workgroups(w.div_ceil(8), h.div_ceil(8), 1);
                }
            }
        }
        trace(|| format!("submit {} passes: {}", ops.len(), ops.iter().map(|o| match o { Op::Pass { entry, .. } => *entry, Op::Copy { .. } => "copy" })
            .collect::<Vec<_>>().join(" ")));
        self.queue.submit([encoder.finish()]);
        trace(|| "submitted".into());
        self.params.clear();
        self.data.clear();
        for s in &mut self.slots {
            if s.as_ref().is_some_and(|s| s.borrowed) { *s = None; }
            if let Some(s) = s { s.held = false; s.touched = false; }
        }
    }

    /// At the end of a frame: pictures nobody has used for a while are let go. A size and format this frame used at
    /// all is kept a second (a wipe that comes and goes shouldn't make new pictures each time); one it didn't use, as
    /// after the export size changed or a 4K clip left the screen, goes after a few frames.
    pub fn end_frame(&mut self) {
        let used: std::collections::HashSet<((u32, u32), wgpu::TextureFormat)> =
            self.slots.iter().flatten().filter(|s| s.idle == 0).map(|s| (s.size, s.format)).collect();
        for s in &mut self.slots {
            let Some(slot) = s else { continue };
            if slot.in_use { continue; }
            slot.idle += 1;
            let keep = if used.contains(&(slot.size, slot.format)) { 30 } else { 3 };
            if slot.idle > keep { *s = None; }
        }
        self.keep_within(IDLE_BUDGET);
    }

    /// Lets go of pictures not in use, the longest unused first, until those kept idle take at most `budget` bytes
    /// (many 4K layers would otherwise keep a frame's worth of pictures each for a second).
    pub fn keep_within(&mut self, budget: u64) {
        let idle = |s: &Slot| !s.in_use && !s.held && !s.borrowed;
        let mut over = self.slots.iter().flatten().filter(|s| idle(s)).map(slot_bytes).sum::<u64>().saturating_sub(budget);
        if over == 0 { return; }
        let mut order: Vec<(u32, usize)> = self.slots.iter().enumerate()
            .filter_map(|(i, s)| s.as_ref().filter(|s| idle(s)).map(|s| (s.idle, i))).collect();
        order.sort_by_key(|o| std::cmp::Reverse(o.0));
        for (_, i) in order {
            if over == 0 { break; }
            if let Some(s) = self.slots[i].take() { over = over.saturating_sub(slot_bytes(&s)); }
        }
    }

    /// Lets go of every picture not in use, for when no frames are coming (the preview paused, an export finished).
    pub fn trim(&mut self) {
        for s in &mut self.slots {
            if s.as_ref().is_some_and(|s| !s.in_use && !s.held) { *s = None; }
        }
    }

    /// Bytes of working pictures held (in use or kept for reuse), and how many.
    pub fn pool_bytes(&self) -> (u64, usize) {
        let live: Vec<&Slot> = self.slots.iter().flatten().filter(|s| !s.borrowed).collect();
        (live.iter().map(|s| slot_bytes(s)).sum(), live.len())
    }

    /// Every pass's pipeline made now (each is compiled the first time it is used otherwise). Gives how long it took.
    pub fn warm_up(&mut self) -> std::time::Duration {
        let start = std::time::Instant::now();
        for entry in ENTRIES { self.pipeline(entry); }
        start.elapsed()
    }

    #[cfg(test)]
    pub fn pool_kinds(&self) -> String {
        let mut kinds = std::collections::BTreeMap::new();
        for s in self.slots.iter().flatten() { *kinds.entry(format!("{}x{} {:?}", s.size.0, s.size.1, s.format)).or_insert(0) += 1; }
        format!("{kinds:?}")
    }

    #[cfg(test)]
    pub fn slots_alive(&self) -> usize { self.slots.iter().flatten().count() }

    // MARK: Out

    /// The 8-bit frame (Rec. 709, premultiplied unless `straight`) into `out`, an `Rgba8Unorm` picture.
    pub fn encode(&mut self, canvas: Tex, out: &wgpu::TextureView, size: (u32, u32), straight: bool) {
        self.flush();
        self.output_pass("encode", self.view(canvas).clone(), Some(out.clone()), None, Params::new().b(0, straight),
                         (size.0.div_ceil(8), size.1.div_ceil(8)));
    }

    fn output_pass(&mut self, entry: &'static str, a: wgpu::TextureView, out8: Option<wgpu::TextureView>,
                   words: Option<&wgpu::Buffer>, params: Params, groups: (u32, u32)) {
        self.pipeline(entry);
        let bytes: Vec<u8> = params.0.iter().flat_map(|v| v.to_le_bytes()).collect();
        let uniform = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render output parameters"), size: bytes.len() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
        });
        self.queue.write_buffer(&uniform, 0, &bytes);
        let bind = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None, layout: &self.out_layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: uniform.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(&a) },
                wgpu::BindGroupEntry { binding: 2, resource: wgpu::BindingResource::TextureView(out8.as_ref().unwrap_or(&self.dummy8)) },
                wgpu::BindGroupEntry { binding: 3, resource: words.unwrap_or(&self.dummy_words).as_entire_binding() },
            ],
        });
        trace(|| format!("output pass {entry}"));
        let mut encoder = self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some(entry) });
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some(entry), timestamp_writes: None });
            pass.set_pipeline(&self.pipelines[entry]);
            pass.set_bind_group(0, &bind, &[]);
            pass.dispatch_workgroups(groups.0, groups.1, 1);
        }
        self.queue.submit([encoder.finish()]);
    }

    /// The export's NV12 (BT.709 video range) of an 8-bit frame, read back. Width and height even.
    pub fn nv12(&mut self, frame8: &wgpu::Texture, out: &mut Vec<u8>) {
        let pending = self.nv12_start(frame8);
        self.finish_read(pending, out);
    }

    /// `nv12` in two halves: the conversion and the copy into a read-back buffer sent to the card now, the bytes
    /// collected by `finish_read` later, so the next frame can be drawn while this one comes back.
    pub fn nv12_start(&mut self, frame8: &wgpu::Texture) -> PendingRead {
        let (w, h) = (frame8.width(), frame8.height());
        let bytes = (w * h * 3 / 2) as u64;
        let luma_words = w * h / 4;
        let words = bytes.div_ceil(4) as u32;
        let size = (words as u64 * 4).max(4);
        if self.nv12_words.as_ref().is_none_or(|b| b.size() != size) {
            self.nv12_words = Some(self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("render nv12"), size, usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
                mapped_at_creation: false,
            }));
        }
        let buffer = self.nv12_words.clone().expect("made above");
        let groups = words.div_ceil(64);
        let (gx, gy) = (groups.min(65535), groups.div_ceil(65535));
        let params = Params::new().u(0, w).u(1, h).u(2, luma_words).u(3, words);
        self.output_pass("nv12", frame8.create_view(&Default::default()), None, Some(&buffer), params, (gx, gy));
        let staging = match self.staging.iter().position(|b| b.size() == size) {
            Some(i) => self.staging.swap_remove(i),
            None => self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("render read back"), size, usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            }),
        };
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_buffer_to_buffer(&buffer, 0, &staging, 0, size);
        let submission = self.queue.submit([encoder.finish()]);
        staging.slice(..).map_async(wgpu::MapMode::Read, |_| {});
        PendingRead { staging, bytes: bytes as usize, submission }
    }

    /// The frame as NV12 into `buffer`, rows `pitch` bytes apart and the colour plane from byte `chroma` (a layout a
    /// texture copy takes: `export::windows_card_out`). Sent to the card, not waited for.
    pub fn nv12_into(&mut self, frame8: &wgpu::Texture, buffer: &wgpu::Buffer, pitch: u32, chroma: u32) {
        let (w, h) = (frame8.width(), frame8.height());
        let words = (buffer.size() / 4) as u32;
        let groups = words.div_ceil(64);
        let (gx, gy) = (groups.min(65535), groups.div_ceil(65535));
        let params = Params::new().u(0, w).u(1, h).u(2, pitch).u(3, words).u(4, chroma);
        self.output_pass("nv12_pitched", frame8.create_view(&Default::default()), None, Some(buffer), params, (gx, gy));
    }

    /// Waits for a read `nv12_start` began (only for its own submission, not frames sent since) and gives its bytes.
    pub fn finish_read(&mut self, p: PendingRead, out: &mut Vec<u8>) {
        trace(|| "waiting for the card".into());
        let _ = self.device.poll(wgpu::PollType::Wait { submission_index: Some(p.submission), timeout: None });
        {
            let data = p.staging.slice(..).get_mapped_range();
            out.clear();
            out.extend_from_slice(&data[..p.bytes.min(data.len())]);
        }
        p.staging.unmap();
        // A couple kept: one waited on while the next is filled.
        if self.staging.len() < 3 { self.staging.push(p.staging); }
    }

    /// The export's P010 of a float canvas (10 bits, video range): Rec. 709 (`mode` 0), or BT.2020 PQ (1) or HLG
    /// (2), as `export::picture::to_p010` and `to_p010_hdr` make it. Width and height even. Waits for it.
    pub fn p010(&mut self, canvas: Tex, mode: u32, out: &mut Vec<u16>) {
        self.flush();
        let (w, h) = self.size(canvas);
        let values = (w * h * 3 / 2) as usize;
        let luma_words = w * h / 2;
        let words = (values as u32).div_ceil(2);
        let size = (words as u64 * 4).max(4);
        let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render p010"), size, usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
            mapped_at_creation: false,
        });
        let groups = words.div_ceil(64);
        let (gx, gy) = (groups.min(65535), groups.div_ceil(65535));
        let params = Params::new().u(0, w).u(1, h).u(2, luma_words).u(3, words).u(4, mode);
        self.output_pass("p010", self.view(canvas).clone(), None, Some(&buffer), params, (gx, gy));
        let read = self.read_buffer(&buffer, size);
        out.clear();
        out.extend(read.as_chunks::<2>().0.iter().take(values).map(|b| u16::from_le_bytes(*b)));
    }

    /// Counts in a buffer of their own by a pass over `frame` (`GpuRenderer::scopes`); the counts, read back.
    pub fn count(&mut self, entry: &'static str, frame: &wgpu::Texture, words: u64, params: Params, groups: (u32, u32)) -> Vec<u32> {
        let size = (words.max(1)) * 4;
        // New buffers start at zero.
        let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render counts"), size, usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC, mapped_at_creation: false,
        });
        self.output_pass(entry, frame.create_view(&Default::default()), None, Some(&buffer), params, groups);
        let bytes = self.read_buffer(&buffer, size);
        bytes.as_chunks::<4>().0.iter().map(|b| u32::from_le_bytes(*b)).collect()
    }

    #[cfg(test)]
    pub fn read_buffer_now(&self, src: &wgpu::Buffer, size: u64) -> Vec<u8> { self.read_buffer(src, size) }

    fn read_buffer(&self, src: &wgpu::Buffer, size: u64) -> Vec<u8> {
        let staging = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render read back"), size, usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_buffer_to_buffer(src, 0, &staging, 0, size);
        self.queue.submit([encoder.finish()]);
        self.map(&staging)
    }

    fn map(&self, staging: &wgpu::Buffer) -> Vec<u8> {
        let slice = staging.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        trace(|| "waiting for the card".into());
        let _ = self.device.poll(wgpu::PollType::wait_indefinitely());
        trace(|| "read back".into());
        let data = slice.get_mapped_range().to_vec();
        staging.unmap();
        data
    }

    /// A texture's rows, tightly packed (`texel` bytes a pixel). Waits for the card.
    pub fn read_texture(&mut self, texture: &wgpu::Texture, texel: u32) -> Vec<u8> {
        self.flush();
        let (w, h) = (texture.width(), texture.height());
        let row = w * texel;
        let padded = row.div_ceil(wgpu::COPY_BYTES_PER_ROW_ALIGNMENT) * wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
        let staging = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("render read back"), size: (padded * h) as u64,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
        });
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo { buffer: &staging,
                layout: wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(padded), rows_per_image: Some(h) } },
            wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 },
        );
        self.queue.submit([encoder.finish()]);
        let data = self.map(&staging);
        let mut out = Vec::with_capacity((row * h) as usize);
        for y in 0..h as usize { out.extend_from_slice(&data[y * padded as usize..][..row as usize]); }
        out
    }
}

/// A line to the test log that survives a crash: the test harness holds back what tests print until they end,
/// and a crashed process never ends. Only in Windows test builds, where the card tests run on GitHub's machines.
#[inline]
fn make_pipeline(device: &wgpu::Device, module: &wgpu::ShaderModule, layout: &wgpu::PipelineLayout, entry: &'static str)
                 -> wgpu::ComputePipeline {
    trace(|| format!("pipeline {entry}"));
    let p = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some(entry), layout: Some(layout), module, entry_point: Some(entry),
        compilation_options: Default::default(), cache: None,
    });
    trace(|| format!("pipeline {entry} made"));
    p
}

pub fn trace(_msg: impl FnOnce() -> String) {
    #[cfg(all(test, windows))]
    {
        use std::io::Write;
        let thread = std::thread::current();
        let line = format!("[gpu {}] {}\n", thread.name().unwrap_or("?"), _msg());
        let mut err = std::io::stderr().lock();
        let _ = err.write_all(line.as_bytes());
        let _ = err.flush();
    }
}

/// Waits for a future that the native back ends finish at once (no async runtime needed).
pub fn pollster_free_wait<F: std::future::Future>(f: F) -> F::Output {
    let mut f = std::pin::pin!(f);
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    loop {
        if let std::task::Poll::Ready(v) = f.as_mut().poll(&mut cx) { return v; }
        std::thread::yield_now();
    }
}
