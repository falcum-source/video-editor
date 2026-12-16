//! The picture renderer on the graphics card: the same steps as the CPU renderer around it (render/mod.rs), as
//! compute shaders, so a frame of several layers with effects is drawn in a few milliseconds instead of tens. The
//! CPU renderer stays the reference, the fallback where there is no usable card, and the path for the few
//! effects listed in `CPU_ONLY`.
//!
//! A frame is a list of layers, lowest first (`LayerInput`): each one's picture (8-bit RGBA or BGRA, NV12 planes,
//! a texture of the card's own such as a hardware decoder's, linear floats, the canvas for an adjustment layer, or
//! other layers for a compound clip), its look, where it goes and its transition. `render_frame` draws them all on
//! the card and gives an 8-bit Rec. 709 texture the preview can show directly (egui_wgpu's
//! `register_native_texture`) and the export can read back as BGRA or NV12 (`read_bgra`, `read_nv12`).
//!
//! The work is recorded as a list of passes and sent in one go per frame; working pictures come from a pool, so a
//! steady stream of frames of one size allocates nothing.

// Until the export and the preview call it, only the tests reach most of this.
#![allow(dead_code)]

pub(crate) mod bench;
mod engine;
pub mod flow;
pub mod probe;
mod layer;
#[cfg(test)]
mod tests;

#[allow(unused_imports)] // for the hooks' callers
pub use engine::PendingRead;
/// Used by the Windows decoders' own device (media/windows/card.rs); nothing else outside needs it.
#[cfg(windows)]
pub(crate) use engine::pollster_free_wait;
pub use layer::needs_cpu;

use super::look::{BlendMode, ClipLook};
use super::lut::LutLibrary;
use super::Image;
use crate::export::plan::{self, Affine, LayerTransition, Role, TransitionLook};
use editor_core::{Clip, Time, TransitionKind};
use engine::{Engine, Params, Tex};

/// How the colours of a YUV picture were made.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Yuv {
    /// BT.601 (standard-definition video) instead of BT.709.
    pub bt601: bool,
    /// Full range (0…255) instead of video range (16…235).
    pub full_range: bool,
}

/// What a texture of the card's own holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Encoding {
    /// 8-bit (or more) Rec. 709 values, straight or premultiplied by alpha.
    Rec709 { premultiplied: bool },
    /// Linear light, premultiplied (16- or 32-bit floats), as the renderer works.
    Linear,
}

/// A layer's own picture.
pub enum LayerSource<'a> {
    /// 8-bit pixels in Rec. 709's curve, rows of `width × 4` bytes: RGBA or BGRA, straight or premultiplied.
    Rgba8 { size: (u32, u32), pixels: &'a [u8], bgra: bool, premultiplied: bool },
    /// An HDR video's frame read in 10 bits (`Picture::deep`): RGBA, 16 bits a channel, opaque, in the file's own
    /// coding (read as Rec. 709's curve, as `Image::from_rgba16` does; the clip's HDR step then reads it as PQ or HLG).
    Rgba16 { size: (u32, u32), pixels: &'a [u16] },
    /// NV12 in memory: a brightness plane (`size`, rows `luma_stride` bytes apart) and a half-size plane of colour
    /// pairs (rows `chroma_stride` apart).
    Nv12 { size: (u32, u32), luma: &'a [u8], luma_stride: u32, chroma: &'a [u8], chroma_stride: u32, yuv: Yuv },
    /// NV12 already on the card (a hardware decoder's planes): `R8Unorm` brightness, `Rg8Unorm` colour pairs.
    Nv12Textures { luma: &'a wgpu::Texture, chroma: &'a wgpu::Texture, yuv: Yuv },
    /// One NV12 texture on the card (`TextureFormat::NV12`, a hardware decoder's picture shared with wgpu, as
    /// `media::CardFrame` holds), read through its two planes.
    Nv12Texture { texture: &'a wgpu::Texture, yuv: Yuv },
    /// A texture on the card (a decoder's output, a cached still).
    Texture { texture: &'a wgpu::Texture, encoding: Encoding },
    /// Linear light, premultiplied, on the processor (a title, a picture file).
    Linear(&'a Image),
    /// What is drawn so far: an adjustment layer acts on what is under it.
    Canvas,
    /// Other layers drawn over nothing: a compound clip's content.
    Nested(Vec<LayerInput<'a>>),
}

/// A transition's movement on the placed picture (`transitions::apply`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Moving {
    pub kind: TransitionKind,
    pub incoming: bool,
    /// Eased, 0…1.
    pub progress: f64,
    /// The timeline time (the glitch's random numbers change with it).
    pub time: Time,
}

/// A title's own in/out animation (`title_motion::animate`), done on the card to its kept picture.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TitleMotion {
    /// The middle of the words (`title_motion::words_centre`), in the picture's pixels.
    pub centre: (f32, f32),
    pub scale: f32,
    /// Pixels down.
    pub offset_y: f32,
    pub opacity: f32,
}

impl TitleMotion {
    /// From the title's state; None at rest. `centre`: None for a title with no words drawn.
    pub fn new(state: &super::title_motion::TitleState, font_size: f32, centre: Option<(f32, f32)>) -> Option<TitleMotion> {
        if state.is_at_rest() { return None; }
        Some(TitleMotion { centre: centre.unwrap_or((0.0, 0.0)), scale: state.scale as f32,
                           offset_y: state.offset_y as f32 * font_size, opacity: state.opacity as f32 })
    }
}

/// One layer of a frame.
pub struct LayerInput<'a> {
    pub source: LayerSource<'a>,
    pub look: &'a ClipLook,
    pub luts: &'a LutLibrary,
    /// Where in the clip's media the frame is: effects', colours' and masks' keyframes are read there.
    pub source_time: Time,
    /// The picture's pixels per pixel of a 1080-high frame (`render::pixel_scale`).
    pub pixel_scale: f32,
    /// Picture pixels to frame pixels, once, or several copies over a motion blur's shutter (`placements`).
    pub placements: Vec<Affine>,
    pub moving: Option<Moving>,
    /// A dip's colour (0 black, 1 white), how much of it, and whether only where the picture shows.
    pub dip: Option<(f32, f32, bool)>,
    /// A wipe: only between these two fractions of the frame's width.
    pub wipe: Option<(f64, f64)>,
    /// Opacity, fades and dissolves together, 0…1.
    pub strength: f32,
    /// A title's own animation, done to its picture before anything else.
    pub title_motion: Option<TitleMotion>,
}

impl<'a> LayerInput<'a> {
    /// A clip's layer at timeline time `t` as the export draws it (export/driver.rs `Drawer::draw`): its look,
    /// placement (motion-blurred over `frame_duration`'s shutter), transition and strength. `original` as in
    /// `export::plan::placement`. None when the clip isn't drawn now (a dip's other half, faded out).
    #[allow(clippy::too_many_arguments)]
    pub fn for_clip(source: LayerSource<'a>, source_size: (u32, u32), clip: &Clip, look: &'a ClipLook, luts: &'a LutLibrary,
                    t: Time, frame: (u32, u32), original: f64, frame_duration: Time,
                    transition: Option<&LayerTransition>) -> Option<LayerInput<'a>> {
        let tr = transition.map(|tr| plan::transition_look(tr, t)).unwrap_or(TransitionLook::NONE);
        let strength = plan::strength(clip, t) * tr.strength;
        if !tr.shown || strength <= 0.001 { return None; }
        let source_time = clip.source_time(t);
        let src = (source_size.0 as f64, source_size.1 as f64);
        let pixel_scale = super::pixel_scale(src, (frame.0 as f64, frame.1 as f64), clip.transform.fit, original);
        let shutter = look.keys.animates_placement().then(|| (frame_duration, look.shutter_angle(source_time)));
        let placements = placements(src, frame, t, shutter, |at| look.keys.transform(clip, at), original);
        let moving = match (tr.moving, transition) {
            (Some(progress), Some(ltr)) => Some(Moving { kind: ltr.kind, incoming: ltr.role == Role::Incoming, progress, time: t }),
            _ => None,
        };
        Some(LayerInput {
            source, look, luts, source_time, pixel_scale, placements, moving,
            dip: tr.dip.filter(|d| d.1 > 0.0).map(|(white, k)| (white, k, !look.masks.is_empty())),
            wipe: tr.wipe, strength: strength as f32, title_motion: None,
        })
    }
}

/// The placements a clip is drawn by at `time` (`place::motion_blurred`).
pub fn placements(src: (f64, f64), frame: (u32, u32), time: Time, shutter: Option<(Time, f64)>,
                  transform: impl Fn(Time) -> editor_core::ClipTransform, original: f64) -> Vec<Affine> {
    layer::placements(src, frame, time, shutter, transform, original)
}

/// A renderer on a device of its own (the export's), on the best graphics card there is: Direct3D 12 first, then
/// Vulkan. `allow_software`: also on a card emulated by the processor (lavapipe, WARP), which is slower than the
/// CPU renderer and only good for tests.
pub fn headless(allow_software: bool) -> Result<GpuRenderer, String> {
    let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
        backends: wgpu::Backends::DX12 | wgpu::Backends::VULKAN | wgpu::Backends::METAL,
        ..Default::default()
    });
    let adapter = engine::pollster_free_wait(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance, ..Default::default()
    })).map_err(|e| format!("No graphics card: {e}"))?;
    engine::trace(|| format!("adapter {:?}, features {:?}", adapter.get_info(), adapter.features()));
    if !allow_software && adapter.get_info().device_type == wgpu::DeviceType::Cpu {
        return Err("Only a software graphics card: drawing on the processor is quicker.".into());
    }
    // NV12 textures, where the card has them: a hardware decoder's pictures go in without a copy.
    let required_features = adapter.features() & (wgpu::Features::TEXTURE_FORMAT_NV12 | wgpu::Features::TEXTURE_FORMAT_16BIT_NORM);
    let desc = wgpu::DeviceDescriptor { label: Some("render"), required_limits: adapter.limits(), required_features, ..Default::default() };
    let (device, queue) = engine::pollster_free_wait(adapter.request_device(&desc)).map_err(|e| e.to_string())?;
    engine::trace(|| "device made".into());
    let mut r = GpuRenderer::new(device, queue)?;
    r.adapter = Some(adapter.get_info());
    Ok(r)
}

/// For tests: one device for the whole test run, made once and never dropped, and a turn on it. Every test that
/// draws on a card takes its renderer from here, so tests never make, use and drop devices at the same time (GitHub's
/// Windows machine, with only Microsoft's software card, crashed when they did).
#[cfg(test)]
pub fn test_renderer() -> Option<(parking_lot::MutexGuard<'static, ()>, GpuRenderer)> {
    static DEVICE: std::sync::OnceLock<Option<(wgpu::Device, wgpu::Queue)>> = std::sync::OnceLock::new();
    static TURN: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
    let turn = TURN.lock();
    let (device, queue) = DEVICE.get_or_init(|| match headless(true) {
        Ok(r) => Some((r.engine.device.clone(), r.engine.queue.clone())),
        Err(e) => { eprintln!("graphics card tests skipped: {e}. On Linux, install Mesa's lavapipe (mesa-vulkan-drivers)."); None }
    }).clone()?;
    Some((turn, GpuRenderer::new(device, queue).ok()?))
}

/// The renderer: keeps its shaders, its pool of pictures and the looks' tables between frames.
pub struct GpuRenderer {
    engine: Engine,
    output: Option<wgpu::Texture>,
    /// The last frame in linear light, kept for a 10-bit read (`read_p010`) until the next frame.
    canvas: Option<Tex>,
    /// The card it draws on, when it made its own device (`headless`).
    pub adapter: Option<wgpu::AdapterInfo>,
    /// For the preview: a picture drawn at under half its size is halved before its effects and colour, not after,
    /// so their cost follows the size it is shown at. Effects' sizes are scaled with it, so the frame looks the
    /// same, but its pixels aren't exactly the export's (which keeps this off).
    pub shrink_before_effects: bool,
}

impl GpuRenderer {
    /// On the app's device (eframe's `render_state`, so the preview can show the frames without copying them).
    /// An error when the card can't run compute shaders (old OpenGL): use the CPU renderer then.
    pub fn new(device: wgpu::Device, queue: wgpu::Queue) -> Result<GpuRenderer, String> {
        Ok(GpuRenderer { engine: Engine::new(device, queue)?, output: None, canvas: None, adapter: None,
                         shrink_before_effects: false })
    }

    pub fn device(&self) -> &wgpu::Device { &self.engine.device }
    /// The renderer's queue (for work of the caller's own that must follow the renderer's on the card).
    pub fn queue(&self) -> &wgpu::Queue { &self.engine.queue }

    /// The renderer's queue (for work of the caller's own on the same device: slow motion's flow, the export's
    /// hand-off to the encoder).
    pub fn queue(&self) -> &wgpu::Queue { &self.engine.queue }

    /// Waits until the card has finished everything sent to it (for timing).
    pub fn wait(&mut self) {
        self.engine.flush();
        let _ = self.engine.device.poll(wgpu::PollType::wait_indefinitely());
    }

    /// A picture file's or a title's picture on the card, to keep and pass each frame as
    /// `LayerSource::Texture { encoding: Encoding::Linear }` instead of sending it again.
    pub fn upload_still(&mut self, img: &Image) -> wgpu::Texture {
        let size = ((img.width as u32).max(1), (img.height as u32).max(1));
        let texture = self.engine.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("render still"),
            size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
            mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2, format: engine::WORK,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST, view_formats: &[],
        });
        if !img.is_empty() {
            self.engine.queue.write_texture(
                wgpu::TexelCopyTextureInfo { texture: &texture, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
                &half_bytes(img),
                wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(size.0 * 8), rows_per_image: Some(size.1) },
                wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
            );
        }
        texture
    }

    /// Draws the layers over opaque black and returns the 8-bit frame (Rec. 709, premultiplied, `Rgba8Unorm`,
    /// `canvas` big). The same texture is drawn into by the next call; it is sent to the card but not waited for.
    pub fn render_frame(&mut self, layers: &[LayerInput], canvas: (u32, u32)) -> wgpu::Texture {
        let size = (canvas.0.max(1), canvas.1.max(1));
        let start = self.engine.run("fill", None, None, size, Params::new().f(3, 1.0));
        let finished = self.draw(layers, start, size);
        let output = self.output_texture(size);
        let view = output.create_view(&Default::default());
        self.engine.encode(finished, &view, size, false);
        // Kept for a 10-bit read until the next frame.
        if let Some(old) = self.canvas.replace(finished) { self.engine.release(old); }
        self.engine.end_frame();
        output
    }

    /// A picture on the card as NV12 (a decoded frame, `media::CardFrame`) as straight 8-bit RGBA bytes, for work
    /// done on bytes (the preview's slow-motion in-between frames).
    pub fn nv12_to_rgba(&mut self, texture: &wgpu::Texture, out: &mut Vec<u8>) {
        let size = (texture.width(), texture.height());
        let plane = |aspect, format| texture.create_view(&wgpu::TextureViewDescriptor { format: Some(format), aspect, ..Default::default() });
        let e = &mut self.engine;
        let y = e.borrow(texture, &plane(wgpu::TextureAspect::Plane0, wgpu::TextureFormat::R8Unorm));
        let uv = e.borrow(texture, &plane(wgpu::TextureAspect::Plane1, wgpu::TextureFormat::Rg8Unorm));
        let yuv = Yuv::default();
        let linear = e.run("in_nv12", Some(y), Some(uv), size, Params::new().b(0, yuv.bt601).b(1, yuv.full_range));
        let output = self.output_texture(size);
        self.engine.encode(linear, &output.create_view(&Default::default()), size, true);
        self.engine.release(linear);
        self.read_rgba(&output, out);
    }

    /// The colour scopes of an 8-bit frame of this renderer (`render_frame`'s), counted on the card: the same
    /// numbers as `crate::scopes::ScopeAnalysis::analyse` of the frame shrunk to `width` by `FramePixels::shrink`
    /// (the vectorscope's cells may fall a rounding the other way). Only the counts come back.
    pub fn scopes(&mut self, frame: &wgpu::Texture, kinds: &[crate::scopes::ScopeKind], width: usize, levels: usize, vector_size: usize)
                  -> crate::scopes::ScopeAnalysis {
        use crate::scopes::{ScopeAnalysis, ScopeGrid, ScopeHistogram, ScopeKind};
        let (w, h) = (frame.width() as usize, frame.height() as usize);
        if w == 0 || h == 0 { return ScopeAnalysis::analyse(&crate::scopes::FramePixels::rgba(0, 0, vec![]), kinds, levels, vector_size); }
        let sw = w.min(width.max(1));
        let sh = ((h * sw + w / 2) / w).max(1);
        let (top, side) = (levels.max(2) - 1, vector_size.max(8));
        let wants = |k| kinds.contains(&k);
        let grid = sw * (top + 1);
        let mut at = 0usize;
        let mut place = |on: bool, n: usize| { let o = at; if on { at += n; } o };
        let (wave, parade) = (place(wants(ScopeKind::Waveform), grid), place(wants(ScopeKind::Parade), 3 * grid));
        let (vector, hist) = (place(wants(ScopeKind::Vectorscope), side * side), place(wants(ScopeKind::Histogram), 4 * 256));
        let flags = wants(ScopeKind::Waveform) as u32 | (wants(ScopeKind::Parade) as u32) << 1
            | (wants(ScopeKind::Vectorscope) as u32) << 2 | (wants(ScopeKind::Histogram) as u32) << 3;
        let params = Params::new().u(0, w as u32).u(1, h as u32).u(2, sw as u32).u(3, sh as u32).u(4, top as u32).u(5, side as u32)
            .u(6, flags).u(7, wave as u32).u(8, parade as u32).u(9, vector as u32).u(10, hist as u32);
        self.engine.flush();
        let counts = self.engine.count("scopes", frame, at as u64, params, ((sw as u32).div_ceil(8), (sh as u32).div_ceil(8)));
        let take = |o: usize, n: usize| counts.get(o..o + n).map(<[u32]>::to_vec).unwrap_or_else(|| vec![0; n]);
        let g = |o: usize, gw: usize, gh: usize| ScopeGrid { width: gw, height: gh, counts: take(o, gw * gh) };
        ScopeAnalysis {
            waveform: wants(ScopeKind::Waveform).then(|| g(wave, sw, top + 1)),
            parade: wants(ScopeKind::Parade).then(|| [g(parade, sw, top + 1), g(parade + grid, sw, top + 1), g(parade + 2 * grid, sw, top + 1)]),
            vectorscope: wants(ScopeKind::Vectorscope).then(|| g(vector, side, side)),
            histogram: wants(ScopeKind::Histogram).then(|| ScopeHistogram {
                red: take(hist, 256), green: take(hist + 256, 256), blue: take(hist + 512, 256), luma: take(hist + 768, 256),
            }),
        }
    }

    /// Lets go of the working pictures kept between frames. For when frames stop for a while: the preview paused, or
    /// the project closed. The next frame makes them again (a few milliseconds).
    pub fn trim(&mut self) { self.engine.trim(); }

    /// Bytes of working pictures kept on the card, and how many.
    pub fn pool_bytes(&self) -> (u64, usize) { self.engine.pool_bytes() }

    fn output_texture(&mut self, size: (u32, u32)) -> wgpu::Texture {
        if let Some(t) = &self.output {
            if (t.width(), t.height()) == size { return t.clone(); }
        }
        let t = self.engine.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("render frame"),
            size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
            mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::STORAGE_BINDING | wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        self.output = Some(t.clone());
        t
    }

    /// A frame (from `render_frame`) read back as premultiplied BGRA, as the export's pictures are. Waits for it.
    pub fn read_bgra(&mut self, frame: &wgpu::Texture, out: &mut Vec<u8>) {
        *out = self.engine.read_texture(frame, 4);
        for px in out.as_chunks_mut::<4>().0 { px.swap(0, 2); }
    }

    /// A frame (from `render_frame`) read back as RGBA (opaque frames: straight and premultiplied are the same).
    pub fn read_rgba(&mut self, frame: &wgpu::Texture, out: &mut Vec<u8>) {
        *out = self.engine.read_texture(frame, 4);
    }

    /// The last frame drawn (`render_frame`) as the encoder's 10-bit P010, from its light before any rounding to 8
    /// bits: Rec. 709 for an SDR export, BT.2020 PQ or HLG for an HDR one (as `export::picture::to_p010` and
    /// `to_p010_hdr`). Width and height must be even. Waits for it.
    pub fn read_p010(&mut self, range: editor_core::hdr::ProjectDynamicRange, out: &mut Vec<u16>) {
        use editor_core::hdr::ProjectDynamicRange as R;
        let Some(canvas) = self.canvas else { out.clear(); return };
        let mode = match range { R::Sdr => 0, R::Pq => 1, R::Hlg => 2 };
        self.engine.p010(canvas, mode, out);
    }

    /// A frame (from `render_frame`) as the encoder's NV12 (BT.709 video range, as `export::picture::to_nv12`),
    /// worked out on the card and read back. Width and height must be even. Waits for it.
    pub fn read_nv12(&mut self, frame: &wgpu::Texture, out: &mut Vec<u8>) {
        self.engine.flush();
        self.engine.nv12(frame, out);
    }

    /// `read_nv12` started: the frame converted and on its way back while the next one is drawn. Collect it with
    /// `finish_read` (before the frame after next is drawn, as the output texture is reused).
    pub fn start_nv12(&mut self, frame: &wgpu::Texture) -> PendingRead {
        self.engine.flush();
        self.engine.nv12_start(frame)
    }

    pub fn finish_read(&mut self, pending: PendingRead, out: &mut Vec<u8>) { self.engine.finish_read(pending, out); }

    /// The frame as NV12 into a buffer of the caller's with rows `pitch` bytes apart and the colour plane from byte
    /// `chroma` (for a copy into an encoder's texture on the card, `export::windows_card_out`). Sent, not waited for.
    pub fn nv12_into(&mut self, frame: &wgpu::Texture, buffer: &wgpu::Buffer, pitch: u32, chroma: u32) {
        self.engine.flush();
        self.engine.nv12_into(frame, buffer, pitch, chroma);
    }

    // MARK: Drawing

    /// The layers over `canvas`, lowest first (`Drawer::draw`); returns the new canvas.
    fn draw(&mut self, layers: &[LayerInput], mut canvas: Tex, size: (u32, u32)) -> Tex {
        self.engine.fast = self.shrink_before_effects;
        for l in layers {
            if l.strength <= 0.001 { continue; }
            let Some(mut src) = self.source(l, canvas, size) else { continue };
            if let Some(m) = l.title_motion { src = layer::title_motion(&mut self.engine, src, &m); }
            let (src, placements, pixel_scale) = self.shrink_first(src, l);
            let src = self.process(src, l, pixel_scale);
            let mut placed = layer::place(&mut self.engine, src, &placements, size);
            if let Some(m) = l.moving {
                match layer::transition(&mut self.engine, placed, m.kind, m.incoming, m.progress, m.time) {
                    Some(moved) => placed = moved,
                    None => continue,
                }
            }
            let mut p = Params::new().f(11, if l.strength < 1.0 { l.strength } else { 1.0 });
            let mut finishing = l.strength < 1.0;
            if let Some((white, k, only_shown)) = l.dip {
                let area = placed.area();
                p = p.u(0, 1).f(1, white).f(2, k.clamp(0.0, 1.0)).b(3, only_shown)
                    .i(4, area.0 as i32).i(5, area.1 as i32).i(6, area.2 as i32).i(7, area.3 as i32);
                finishing = true;
            }
            if let Some((a, b)) = l.wipe {
                let w = size.0 as f64;
                let (a, b) = (a * w, b * w);
                p = p.u(8, 1).f(9, a as f32).f(10, b as f32);
                placed.bounds.x0 = placed.bounds.x0.max(a as f32);
                placed.bounds.x1 = placed.bounds.x1.min(b as f32);
                finishing = true;
            }
            if finishing { placed.tex = self.engine.then("finish", placed.tex, p); }
            let area = placed.area();
            let q = Params::new().u(0, blend_code(l.look.blend))
                .i(4, area.0 as i32).i(5, area.1 as i32).i(6, area.2 as i32).i(7, area.3 as i32);
            let next = self.engine.run("blend", Some(placed.tex), Some(canvas), size, q);
            self.engine.release(placed.tex);
            self.engine.release(canvas);
            canvas = next;
        }
        canvas
    }

    /// The layer's picture on the card in linear light, premultiplied.
    fn source(&mut self, l: &LayerInput, canvas: Tex, size: (u32, u32)) -> Option<Tex> {
        let e = &mut self.engine;
        Some(match &l.source {
            LayerSource::Rgba8 { size: s, pixels, bgra, premultiplied } => {
                if s.0 == 0 || s.1 == 0 || pixels.len() < (s.0 * s.1 * 4) as usize { return None; }
                let up = e.upload(*s, wgpu::TextureFormat::Rgba8Unorm, &pixels[..(s.0 * s.1 * 4) as usize], s.0 * 4);
                let out = e.run("in_rgba8", Some(up), None, *s, Params::new().b(0, *bgra).b(1, *premultiplied));
                e.release(up);
                out
            }
            LayerSource::Rgba16 { size: s, pixels } => {
                let n = (s.0 * s.1 * 4) as usize;
                if s.0 == 0 || s.1 == 0 || pixels.len() < n { return None; }
                let up = if e.device.features().contains(wgpu::Features::TEXTURE_FORMAT_16BIT_NORM) {
                    // Sent as it is.
                    let bytes: Vec<u8> = pixels[..n].iter().flat_map(|v| v.to_le_bytes()).collect();
                    e.upload(*s, wgpu::TextureFormat::Rgba16Unorm, &bytes, s.0 * 8)
                } else {
                    // As half floats: their 11 bits keep a 10-bit picture's steps.
                    e.upload(*s, engine::WORK, &unorm16_as_half(&pixels[..n]), s.0 * 8)
                };
                let out = e.run("in_rgba16", Some(up), None, *s, Params::new());
                e.release(up);
                out
            }
            LayerSource::Nv12 { size: s, luma, luma_stride, chroma, chroma_stride, yuv } => {
                if s.0 == 0 || s.1 == 0 { return None; }
                let half = (s.0.div_ceil(2), s.1.div_ceil(2));
                if luma.len() < (luma_stride * (s.1 - 1) + s.0) as usize
                    || chroma.len() < (chroma_stride * (half.1 - 1) + half.0 * 2) as usize { return None; }
                let y = e.upload(*s, wgpu::TextureFormat::R8Unorm, luma, *luma_stride);
                let uv = e.upload(half, wgpu::TextureFormat::Rg8Unorm, chroma, *chroma_stride);
                let out = e.run("in_nv12", Some(y), Some(uv), *s, Params::new().b(0, yuv.bt601).b(1, yuv.full_range));
                e.release(y);
                e.release(uv);
                out
            }
            LayerSource::Nv12Textures { luma, chroma, yuv } => {
                let s = (luma.width(), luma.height());
                let y = e.borrow(luma, &luma.create_view(&Default::default()));
                let uv = e.borrow(chroma, &chroma.create_view(&Default::default()));
                e.run("in_nv12", Some(y), Some(uv), s, Params::new().b(0, yuv.bt601).b(1, yuv.full_range))
            }
            LayerSource::Nv12Texture { texture, yuv } => {
                let s = (texture.width(), texture.height());
                let plane = |aspect, format| texture.create_view(&wgpu::TextureViewDescriptor {
                    format: Some(format), aspect, ..Default::default()
                });
                let y = e.borrow(texture, &plane(wgpu::TextureAspect::Plane0, wgpu::TextureFormat::R8Unorm));
                let uv = e.borrow(texture, &plane(wgpu::TextureAspect::Plane1, wgpu::TextureFormat::Rg8Unorm));
                e.run("in_nv12", Some(y), Some(uv), s, Params::new().b(0, yuv.bt601).b(1, yuv.full_range))
            }
            LayerSource::Texture { texture, encoding } => {
                let s = (texture.width(), texture.height());
                let t = e.borrow(texture, &texture.create_view(&Default::default()));
                match encoding {
                    // Read in the texture's own channel order, whatever its format's.
                    Encoding::Rec709 { premultiplied } => e.run("in_rgba8", Some(t), None, s, Params::new().b(1, *premultiplied)),
                    Encoding::Linear => e.run("copy", Some(t), None, s, Params::new()),
                }
            }
            LayerSource::Linear(img) => {
                if img.is_empty() { return None; }
                upload_linear(e, img)
            }
            LayerSource::Canvas => e.run("copy", Some(canvas), None, size, Params::new()),
            LayerSource::Nested(inner) => {
                let clear = e.run("fill", None, None, size, Params::new());
                self.draw(inner, clear, size)
            }
        })
    }

    /// Steps 1–3 (`render::process`): on the card, or on the processor for the effects it can't draw alike.
    /// `shrink_before_effects`: the picture halved while every copy of it is drawn at under half its size (as
    /// `layer::place` would halve it after), with its placements and pixel scale to match.
    fn shrink_first(&mut self, mut src: Tex, l: &LayerInput) -> (Tex, Vec<crate::export::plan::Affine>, f32) {
        let mut placements = l.placements.clone();
        let mut pixel_scale = l.pixel_scale;
        let own_picture = !matches!(l.source, LayerSource::Canvas | LayerSource::Nested(_)) && l.title_motion.is_none();
        if !self.shrink_before_effects || !own_picture || placements.is_empty() { return (src, placements, pixel_scale); }
        loop {
            let smallest = placements.iter().map(|m| { let (x, y) = m.scales(); x.min(y) }).fold(f64::INFINITY, f64::min);
            let (w, h) = self.engine.size(src);
            if smallest >= 0.5 || w < 8 || h < 8 { break; }
            let half = self.engine.run("halve", Some(src), None, ((w / 2).max(1), (h / 2).max(1)), Params::new());
            self.engine.release(src);
            let f = w as f64 / self.engine.size(half).0 as f64;
            placements = placements.iter().map(|m| m.for_smaller(f)).collect();
            pixel_scale /= f as f32;
            src = half;
        }
        (src, placements, pixel_scale)
    }

    fn process(&mut self, t: Tex, l: &LayerInput, pixel_scale: f32) -> Tex {
        let look = l.look;
        if super::changes_nothing(look) { return t; }
        if needs_cpu(&look.effects) {
            let mut img = match &l.source {
                // Halved first (`shrink_first`): what is on the card now.
                _ if pixel_scale != l.pixel_scale => self.read_linear(t),
                LayerSource::Linear(img) => (*img).clone(),
                LayerSource::Rgba8 { size, pixels, bgra: false, premultiplied: false } =>
                    Image::from_rgba(size.0 as usize, size.1 as usize, pixels),
                LayerSource::Rgba8 { size, pixels, bgra: true, premultiplied: true } =>
                    Image::from_bgra_premultiplied(size.0 as usize, size.1 as usize, pixels),
                _ => self.read_linear(t),
            };
            self.engine.release(t);
            super::process(&mut img, look, l.source_time, pixel_scale, l.luts);
            return upload_linear(&mut self.engine, &img);
        }
        let e = &mut self.engine;
        // An HDR file's picture is read as what it is first (render/hdr.rs).
        let t = match &look.hdr { Some(h) => layer::hdr(e, t, h), None => t };
        let t = layer::effects(e, t, &look.effects, pixel_scale, l.source_time,
                               look.subject.as_ref().map(|s| &*s.0 as &dyn crate::render::effects::SubjectMatte));
        // An HDR clip drawn for HDR keeps its light above white through the grade, as on the processor.
        let keep = look.hdr.as_ref().is_some_and(|h| h.mapping.is_none());
        // Animated colour numbers are taken at this frame (color_keyframes.rs).
        let color = look.color.at(l.source_time);
        let t = layer::colour(e, t, &color, l.source_time, l.luts, keep);
        let t = layer::grade_on_picture(e, t, &color.grade, keep);
        layer::masks(e, t, &look.masks, pixel_scale, l.source_time)
    }

    /// A working picture read back into the processor's `Image`.
    fn read_linear(&mut self, t: Tex) -> Image {
        let (w, h) = self.engine.size(t);
        let texture = self.engine.texture(t).clone();
        let bytes = self.engine.read_texture(&texture, 8);
        let mut img = Image::new(w as usize, h as usize);
        for (p, b) in img.px.iter_mut().zip(bytes.as_chunks::<8>().0) {
            *p = std::array::from_fn(|k| half_to_f32(u16::from_le_bytes([b[k * 2], b[k * 2 + 1]])));
        }
        img
    }
}

/// Sent as half floats, which the renderer works in anyway: half the bytes of full ones.
fn upload_linear(e: &mut Engine, img: &Image) -> Tex {
    let size = (img.width as u32, img.height as u32);
    let t = e.upload(size, engine::WORK, &half_bytes(img), size.0 * 8);
    // Uploads are held until the batch is sent; this copy is what the layer's steps work on and give back.
    let out = e.run("copy", Some(t), None, size, Params::new());
    e.release(t);
    out
}

fn unorm16_as_half(values: &[u16]) -> Vec<u8> {
    use rayon::prelude::*;
    let mut bytes = vec![0u8; values.len() * 2];
    bytes.par_chunks_mut(2 * 16384).zip(values.par_chunks(16384)).for_each(|(out, vs)| {
        for (o, v) in out.as_chunks_mut::<2>().0.iter_mut().zip(vs) {
            *o = f32_to_half(*v as f32 / 65535.0).to_le_bytes();
        }
    });
    bytes
}

fn half_bytes(img: &Image) -> Vec<u8> {
    use rayon::prelude::*;
    let mut bytes = vec![0u8; img.px.len() * 8];
    bytes.par_chunks_mut(8 * 4096).zip(img.px.par_chunks(4096)).for_each(|(out, px)| {
        for (o, p) in out.as_chunks_mut::<8>().0.iter_mut().zip(px) {
            for k in 0..4 { o[k * 2..k * 2 + 2].copy_from_slice(&f32_to_half(p[k]).to_le_bytes()); }
        }
    });
    bytes
}

/// The nearest 16-bit float (ties to even), as the card would round it.
fn f32_to_half(v: f32) -> u16 {
    let x = v.to_bits();
    let sign = ((x >> 16) & 0x8000) as u16;
    let exp = ((x >> 23) & 0xff) as i32;
    let mant = x & 0x7f_ffff;
    if exp == 255 { return sign | 0x7c00 | if mant != 0 { 0x200 } else { 0 }; }
    let e = exp - 127 + 15;
    if e >= 31 { return sign | 0x7c00; }
    if e <= 0 {
        // Too small for a normal half: a subnormal one, or zero.
        if e < -10 { return sign; }
        let m = mant | 0x80_0000;
        let shift = (14 - e) as u32;
        let n = (m + (1 << (shift - 1)) - 1 + ((m >> shift) & 1)) >> shift;
        return sign | n as u16;
    }
    let v = ((e as u32) << 23) | mant;
    let r = (v + 0xfff + ((v >> 13) & 1)) >> 13;
    sign | r.min(0x7c00) as u16
}

/// A 16-bit float's value.
fn half_to_f32(h: u16) -> f32 {
    let sign = if h & 0x8000 != 0 { -1.0 } else { 1.0 };
    let exp = ((h >> 10) & 0x1f) as i32;
    let frac = (h & 0x3ff) as f32;
    sign * match exp {
        0 => frac * 2f32.powi(-24),
        31 => if frac == 0.0 { f32::INFINITY } else { f32::NAN },
        _ => (1.0 + frac / 1024.0) * 2f32.powi(exp - 15),
    }
}

/// The blend modes' numbers in the shader (`blend_mix`).
fn blend_code(mode: BlendMode) -> u32 {
    match mode {
        BlendMode::Normal => 0,
        BlendMode::Add => 1,
        BlendMode::Multiply => 2,
        BlendMode::Screen => 3,
        BlendMode::Overlay => 4,
        BlendMode::SoftLight => 5,
        BlendMode::HardLight => 6,
        BlendMode::Darken => 7,
        BlendMode::Lighten => 8,
        BlendMode::ColorDodge => 9,
        BlendMode::ColorBurn => 10,
        BlendMode::Difference => 11,
        BlendMode::Exclusion => 12,
        BlendMode::Hue => 13,
        BlendMode::Saturation => 14,
        BlendMode::Color => 15,
        BlendMode::Luminosity => 16,
    }
}
