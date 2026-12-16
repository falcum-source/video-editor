//! Slow motion's optical flow on the graphics card (shaders/flow.wgsl): the block matching and median of
//! render/flow.rs on the grey pyramid, then the full-size frames moved and mixed. The grey copies are made on the
//! processor (small), everything else on the card; the motion is read back (a few kilobytes) to see whether the
//! frames match well enough, and then the frame. Its own pipelines on a device it is given, so it works beside
//! whichever renderer made that device.

use crate::render::flow::{self, Field, Luma, Made, Vector};
use parking_lot::Mutex;

/// The uniform block, as shaders/flow.wgsl lays it out.
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Params {
    w: u32, h: u32, bw: u32, bh: u32,
    pbw: u32, pbh: u32, radius: i32, length_cost: i32,
    pw: u32, ph: u32, fbw: u32, fbh: u32,
    step: f32, mix: f32, use_field: u32, pad: u32,
}

impl Params {
    fn bytes(&self) -> Vec<u8> {
        let words: [u32; 16] = [self.w, self.h, self.bw, self.bh, self.pbw, self.pbh, self.radius as u32, self.length_cost as u32,
                                self.pw, self.ph, self.fbw, self.fbh, self.step.to_bits(), self.mix.to_bits(), self.use_field, self.pad];
        words.iter().flat_map(|w| w.to_le_bytes()).collect()
    }
}

/// The picture-sized buffers, kept from one frame to the next while the size stays.
struct Pictures { size: (u32, u32), a: wgpu::Buffer, b: wgpu::Buffer, out: wgpu::Buffer, staging: wgpu::Buffer }

pub struct FlowGpu {
    device: wgpu::Device,
    queue: wgpu::Queue,
    layout: wgpu::BindGroupLayout,
    search: wgpu::ComputePipeline,
    median: wgpu::ComputePipeline,
    warp: wgpu::ComputePipeline,
    smear: wgpu::ComputePipeline,
    pictures: Mutex<Option<Pictures>>,
}

impl std::fmt::Debug for FlowGpu {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("FlowGpu") }
}

fn entry(binding: u32, kind: wgpu::BufferBindingType) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding, visibility: wgpu::ShaderStages::COMPUTE,
        ty: wgpu::BindingType::Buffer { ty: kind, has_dynamic_offset: false, min_binding_size: None }, count: None,
    }
}

impl FlowGpu {
    /// Its shaders on `device`. None when the card can't run them (no compute shaders).
    pub fn new(device: wgpu::Device, queue: wgpu::Queue) -> Option<FlowGpu> {
        let limits = device.limits();
        if limits.max_compute_workgroups_per_dimension == 0 || limits.max_storage_buffers_per_shader_stage < 7 { return None; }
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("flow"), source: wgpu::ShaderSource::Wgsl(include_str!("shaders/flow.wgsl").into()),
        });
        let read = wgpu::BufferBindingType::Storage { read_only: true };
        let write = wgpu::BufferBindingType::Storage { read_only: false };
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("flow"),
            entries: &[entry(0, wgpu::BufferBindingType::Uniform), entry(1, read), entry(2, read), entry(3, read), entry(4, write),
                       entry(5, read), entry(6, read), entry(7, write)],
        });
        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("flow"), bind_group_layouts: &[&layout], push_constant_ranges: &[],
        });
        let make = |entry: &'static str| device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
            label: Some(entry), layout: Some(&pipeline_layout), module: &module, entry_point: Some(entry),
            compilation_options: Default::default(), cache: None,
        });
        let (search, median, warp, smear) = (make("search"), make("median"), make("warp"), make("smear"));
        Some(FlowGpu { device, queue, layout, search, median, warp, smear, pictures: Mutex::new(None) })
    }

    fn buffer(&self, label: &str, size: u64, usage: wgpu::BufferUsages) -> wgpu::Buffer {
        self.device.create_buffer(&wgpu::BufferDescriptor { label: Some(label), size: size.max(16), usage, mapped_at_creation: false })
    }

    fn filled(&self, label: &str, data: &[u8], usage: wgpu::BufferUsages) -> wgpu::Buffer {
        let b = self.buffer(label, data.len().next_multiple_of(4) as u64, usage | wgpu::BufferUsages::COPY_DST);
        let mut padded = data.to_vec();
        padded.resize(data.len().next_multiple_of(4).max(16), 0);
        self.queue.write_buffer(&b, 0, &padded[..data.len().next_multiple_of(4)]);
        b
    }

    fn luma(&self, l: &Luma) -> wgpu::Buffer {
        let bytes: Vec<u8> = l.v.iter().flat_map(|v| v.to_le_bytes()).collect();
        self.filled("flow luma", &bytes, wgpu::BufferUsages::STORAGE)
    }

    #[allow(clippy::too_many_arguments)]
    fn bind(&self, params: &Params, la: &wgpu::Buffer, lb: &wgpu::Buffer, fin: &wgpu::Buffer, fout: &wgpu::Buffer,
            pa: &wgpu::Buffer, pb: &wgpu::Buffer, pout: &wgpu::Buffer) -> wgpu::BindGroup {
        let uniform = self.filled("flow params", &params.bytes(), wgpu::BufferUsages::UNIFORM);
        fn e(binding: u32, b: &wgpu::Buffer) -> wgpu::BindGroupEntry<'_> { wgpu::BindGroupEntry { binding, resource: b.as_entire_binding() } }
        self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("flow"), layout: &self.layout,
            entries: &[e(0, &uniform), e(1, la), e(2, lb), e(3, fin), e(4, fout), e(5, pa), e(6, pb), e(7, pout)],
        })
    }

    fn read(&self, buffer: &wgpu::Buffer, size: u64) -> Vec<u8> {
        let staging = self.buffer("flow read", size, wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST);
        let mut enc = self.device.create_command_encoder(&Default::default());
        enc.copy_buffer_to_buffer(buffer, 0, &staging, 0, size);
        self.queue.submit([enc.finish()]);
        self.map(&staging, size)
    }

    fn map(&self, staging: &wgpu::Buffer, size: u64) -> Vec<u8> {
        let slice = staging.slice(..size);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        let _ = self.device.poll(wgpu::PollType::wait_indefinitely());
        let data = slice.get_mapped_range().to_vec();
        staging.unmap();
        data
    }

    /// The motion between two grey pyramids (largest level first), found on the card: render/flow.rs's `flow`.
    pub fn flow(&self, a: &[Luma], b: &[Luma]) -> Field {
        let storage = wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC;
        let dummy = self.buffer("flow none", 16, wgpu::BufferUsages::STORAGE);
        let dummy_out = self.buffer("flow none out", 16, wgpu::BufferUsages::STORAGE);
        let mut enc = self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("flow") });
        let mut prior: Option<(wgpu::Buffer, (usize, usize))> = None;
        // Every bind group's buffers are kept until the commands are sent.
        let mut keep = vec![];
        for level in (0..a.len()).rev() {
            let (bw, bh) = flow::blocks(&a[level]);
            let size = (bw * bh * 16) as u64;
            let (la, lb) = (self.luma(&a[level]), self.luma(&b[level]));
            let found = self.buffer("flow field", size, storage);
            let (pbw, pbh) = prior.as_ref().map_or((0, 0), |p| p.1);
            let params = Params { w: a[level].w as u32, h: a[level].h as u32, bw: bw as u32, bh: bh as u32, pbw: pbw as u32, pbh: pbh as u32,
                                  radius: if prior.is_none() { flow::COARSE_RADIUS } else { flow::FINE_RADIUS },
                                  length_cost: flow::LENGTH_COST, ..Default::default() };
            let groups = (bw.div_ceil(8) as u32, bh.div_ceil(8) as u32);
            let search = self.bind(&params, &la, &lb, prior.as_ref().map_or(&dummy, |p| &p.0), &found, &dummy, &dummy, &dummy_out);
            {
                let mut pass = enc.begin_compute_pass(&Default::default());
                pass.set_pipeline(&self.search);
                pass.set_bind_group(0, &search, &[]);
                pass.dispatch_workgroups(groups.0, groups.1, 1);
            }
            let next = if level == 0 {
                let smoothed = self.buffer("flow field", size, storage);
                let group = self.bind(&params, &la, &lb, &found, &smoothed, &dummy, &dummy, &dummy_out);
                {
                    let mut pass = enc.begin_compute_pass(&Default::default());
                    pass.set_pipeline(&self.median);
                    pass.set_bind_group(0, &group, &[]);
                    pass.dispatch_workgroups(groups.0, groups.1, 1);
                }
                keep.push(found);
                smoothed
            } else { found };
            keep.push(la);
            keep.push(lb);
            if let Some(p) = prior.take() { keep.push(p.0); }
            prior = Some((next, (bw, bh)));
        }
        self.queue.submit([enc.finish()]);
        let (buffer, (bw, bh)) = prior.expect("at least one level");
        let bytes = self.read(&buffer, (bw * bh * 16) as u64);
        let v = bytes.chunks_exact(16).map(|c| {
            let i = |k: usize| i32::from_le_bytes([c[k], c[k + 1], c[k + 2], c[k + 3]]);
            Vector { dx: i(0), dy: i(4), sad: i(8), pad: i(12) }
        }).collect();
        Field { bw, bh, v }
    }

    /// The picture-sized buffers for `w` × `h`, made again when the size changes.
    fn pictures_for<'p>(&self, pictures: &'p mut Option<Pictures>, w: usize, h: usize) -> &'p Pictures {
        let bytes = (w * h * 4) as u64;
        if pictures.as_ref().is_none_or(|p| p.size != (w as u32, h as u32)) {
            let input = wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST;
            *pictures = Some(Pictures {
                size: (w as u32, h as u32),
                a: self.buffer("flow picture a", bytes, input), b: self.buffer("flow picture b", bytes, input),
                out: self.buffer("flow picture", bytes, wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC),
                staging: self.buffer("flow picture read", bytes, wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST),
            });
        }
        pictures.as_ref().expect("just made")
    }

    /// Motion blur on the card (`render::flow::smear` of `now`, by the motion from `now` to `before` measured at
    /// `step`). None when the picture is too big for the card's buffers; Some(None) when the frames don't match
    /// well enough to blur (a cut).
    #[allow(clippy::too_many_arguments)]
    pub fn smear_bgra(&self, now: &[u8], before: &[u8], w: usize, h: usize, step: usize, quality: u32, scale: f32) -> Option<Option<Vec<u8>>> {
        let bytes = (w * h * 4) as u64;
        if w == 0 || h == 0 || bytes > self.device.limits().max_storage_buffer_binding_size as u64 { return None; }
        let (pa, pb) = (flow::pyramid(flow::luma_bgra(now, w, h, step)), flow::pyramid(flow::luma_bgra(before, w, h, step)));
        let field = self.flow(&pa, &pb);
        if field.mean_difference() > flow::TRUSTED { return Some(None); }
        let s = flow::Smear::new(scale, w, h, quality);
        let mut pictures = self.pictures.lock();
        let p = self.pictures_for(&mut pictures, w, h);
        self.queue.write_buffer(&p.a, 0, now);
        let field_bytes: Vec<u8> = field.v.iter().flat_map(|v| [v.dx, v.dy, v.sad, v.pad]).flat_map(|i| i.to_le_bytes()).collect();
        let motion = self.filled("flow motion", &field_bytes, wgpu::BufferUsages::STORAGE);
        let (dummy, dummy_out) = (self.buffer("flow none", 16, wgpu::BufferUsages::STORAGE), self.buffer("flow none out", 16, wgpu::BufferUsages::STORAGE));
        let params = Params { pw: w as u32, ph: h as u32, fbw: field.bw as u32, fbh: field.bh as u32, step: step as f32, mix: s.scale,
                              use_field: s.max_taps, pad: s.max_len.to_bits(), ..Default::default() };
        let group = self.bind(&params, &dummy, &dummy, &motion, &dummy_out, &p.a, &p.b, &p.out);
        let mut enc = self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("flow smear") });
        {
            let mut pass = enc.begin_compute_pass(&Default::default());
            pass.set_pipeline(&self.smear);
            pass.set_bind_group(0, &group, &[]);
            pass.dispatch_workgroups((w as u32).div_ceil(16), (h as u32).div_ceil(16), 1);
        }
        enc.copy_buffer_to_buffer(&p.out, 0, &p.staging, 0, bytes);
        self.queue.submit([enc.finish()]);
        Some(Some(self.map(&p.staging, bytes)))
    }

    /// The in-between BGRA frame (`render::flow::in_between_bgra` on the card): by optical flow when `use_flow`
    /// and the frames match, else blended. None when the picture is too big for the card's buffers.
    pub fn in_between_bgra(&self, a: &[u8], b: &[u8], w: usize, h: usize, mix: f32, use_flow: bool) -> Option<(Vec<u8>, Made)> {
        let bytes = (w * h * 4) as u64;
        if w == 0 || h == 0 || bytes > self.device.limits().max_storage_buffer_binding_size as u64 { return None; }
        let found = if use_flow {
            let step = flow::work_step(w);
            let (pa, pb) = (flow::pyramid(flow::luma_bgra(a, w, h, step)), flow::pyramid(flow::luma_bgra(b, w, h, step)));
            let field = self.flow(&pa, &pb);
            (field.mean_difference() <= flow::TRUSTED).then_some((field, step))
        } else { None };
        let mut pictures = self.pictures.lock();
        let p = self.pictures_for(&mut pictures, w, h);
        self.queue.write_buffer(&p.a, 0, a);
        self.queue.write_buffer(&p.b, 0, b);
        let (field_bytes, fbw, fbh, step) = match &found {
            Some((f, step)) => (f.v.iter().flat_map(|v| [v.dx, v.dy, v.sad, v.pad]).flat_map(|i| i.to_le_bytes()).collect(), f.bw, f.bh, *step),
            None => (vec![0u8; 16], 1, 1, 1),
        };
        let field = self.filled("flow motion", &field_bytes, wgpu::BufferUsages::STORAGE);
        let (dummy, dummy_out) = (self.buffer("flow none", 16, wgpu::BufferUsages::STORAGE), self.buffer("flow none out", 16, wgpu::BufferUsages::STORAGE));
        let params = Params { pw: w as u32, ph: h as u32, fbw: fbw as u32, fbh: fbh as u32, step: step as f32, mix,
                              use_field: found.is_some() as u32, ..Default::default() };
        let group = self.bind(&params, &dummy, &dummy, &field, &dummy_out, &p.a, &p.b, &p.out);
        let mut enc = self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("flow warp") });
        {
            let mut pass = enc.begin_compute_pass(&Default::default());
            pass.set_pipeline(&self.warp);
            pass.set_bind_group(0, &group, &[]);
            pass.dispatch_workgroups((w as u32).div_ceil(16), (h as u32).div_ceil(16), 1);
        }
        enc.copy_buffer_to_buffer(&p.out, 0, &p.staging, 0, bytes);
        self.queue.submit([enc.finish()]);
        let out = self.map(&p.staging, bytes);
        Some((out, if found.is_some() { Made::FlowOnCard } else { Made::Blended }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::render::flow::{bright, pattern};

    fn card() -> Option<(parking_lot::MutexGuard<'static, ()>, FlowGpu)> {
        let (turn, r) = super::super::test_renderer()?;
        Some((turn, FlowGpu::new(r.device().clone(), r.queue().clone())?))
    }

    #[test]
    fn the_card_finds_the_same_motion() {
        let Some((_turn, gpu)) = card() else { return };
        let (w, h) = (320, 180);
        let (a, b) = (pattern(w, h, 100, 70, 32), pattern(w, h, 116, 70, 32));
        let (pa, pb) = (flow::pyramid(flow::luma_bgra(&a, w, h, 1)), flow::pyramid(flow::luma_bgra(&b, w, h, 1)));
        assert_eq!(gpu.flow(&pa, &pb), flow::flow(&pa, &pb));
    }

    #[test]
    fn the_cards_in_between_frame_matches_the_processors() {
        let Some((_turn, gpu)) = card() else { return };
        let (w, h) = (320, 180);
        let (a, b) = (pattern(w, h, 100, 70, 32), pattern(w, h, 116, 70, 32));
        for (mix, use_flow) in [(0.5, true), (0.25, true), (0.5, false)] {
            let (card, made) = gpu.in_between_bgra(&a, &b, w, h, mix, use_flow).expect("fits");
            let (cpu, cpu_made) = flow::in_between_bgra(&a, &b, w, h, mix, use_flow);
            assert_eq!(made == Made::FlowOnCard, cpu_made == Made::FlowOnProcessor);
            let worst = card.iter().zip(&cpu).map(|(x, y)| x.abs_diff(*y)).max().unwrap_or(0);
            assert!(worst <= 1, "{mix} {use_flow}: {worst}");
        }
        let (mid, _) = gpu.in_between_bgra(&a, &b, w, h, 0.5, true).expect("fits");
        assert!((bright(&mid, w).0 - 123.5).abs() < 1.0);
    }
}
