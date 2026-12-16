//! Picture files (JPEG, PNG, HEIC…) through Windows' picture decoders (WIC), turned upright from the camera's
//! orientation tag and shrunk while decoding.

use super::com;
use crate::media::maths;
use crate::media::Frame;
use editor_core::Time;
use std::path::Path;
use windows::core::{w, Result, PCWSTR};
use windows::Win32::Foundation::{E_FAIL, GENERIC_READ};
use windows::Win32::Graphics::Imaging::*;
use windows::Win32::System::Com::StructuredStorage::PropVariantToUInt16;
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER};

struct Opened {
    factory: IWICImagingFactory,
    frame: IWICBitmapFrameDecode,
    width: u32,
    height: u32,
    orientation: u16,
}

fn open(path: &Path) -> Result<Opened> {
    com::ensure();
    let name = com::wide(path);
    // SAFETY: WIC calls with a live, zero-terminated path; results checked.
    unsafe {
        let factory: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)?;
        let decoder =
            factory.CreateDecoderFromFilename(PCWSTR(name.as_ptr()), None, GENERIC_READ, WICDecodeMetadataCacheOnDemand)?;
        let frame = decoder.GetFrame(0)?;
        let (mut width, mut height) = (0u32, 0u32);
        frame.GetSize(&mut width, &mut height)?;
        if width == 0 || height == 0 { return Err(E_FAIL.into()); }
        let orientation = orientation(&frame).unwrap_or(1);
        Ok(Opened { factory, frame, width, height, orientation })
    }
}

/// The camera's orientation tag (1–8), where the format keeps one.
unsafe fn orientation(frame: &IWICBitmapFrameDecode) -> Option<u16> {
    let reader = frame.GetMetadataQueryReader().ok()?;
    let names: [PCWSTR; 3] = [w!("/app1/ifd/{ushort=274}"), w!("/ifd/{ushort=274}"), w!("System.Photo.Orientation")];
    for name in names {
        let mut v = com::Variant(Default::default());
        if reader.GetMetadataByName(name, &mut v.0).is_ok() {
            if let Ok(o) = PropVariantToUInt16(&v.0) {
                if (1..=8).contains(&o) { return Some(o); }
            }
        }
    }
    None
}

/// Upright size in pixels.
pub fn size(path: &Path) -> Result<(u32, u32)> {
    let o = open(path)?;
    Ok(maths::exif_upright_size(o.width, o.height, o.orientation))
}

/// Decodes the picture upright, no wider than `max_width`.
pub fn decode(path: &Path, max_width: u32) -> Result<Frame> {
    let o = open(path)?;
    let (uw, uh) = maths::exif_upright_size(o.width, o.height, o.orientation);
    let (tw, th) = maths::fit_width(uw, uh, max_width);
    // The size before turning upright.
    let (dw, dh) = maths::exif_upright_size(tw, th, o.orientation);
    // SAFETY: WIC calls on objects we own; the pixel buffer is exactly stride × height bytes.
    let rgba = unsafe {
        let source: IWICBitmapSource = if (dw, dh) != (o.width, o.height) {
            let scaler = o.factory.CreateBitmapScaler()?;
            scaler.Initialize(&o.frame, dw, dh, WICBitmapInterpolationModeFant)?;
            scaler.into()
        } else {
            o.frame.clone().into()
        };
        let converter = o.factory.CreateFormatConverter()?;
        converter.Initialize(
            &source,
            &GUID_WICPixelFormat32bppRGBA,
            WICBitmapDitherTypeNone,
            None,
            0.0,
            WICBitmapPaletteTypeCustom,
        )?;
        let mut rgba = vec![0u8; dw as usize * dh as usize * 4];
        converter.CopyPixels(std::ptr::null(), dw * 4, &mut rgba)?;
        rgba
    };
    let (rgba, width, height) = maths::orient_exif(rgba, dw, dh, o.orientation);
    Ok(Frame { width, height, rgba, card: None, deep: None, time: Time::ZERO })
}
