//! Which video encoders this PC has: the graphics chip's (NVIDIA NVENC, Intel Quick Sync, AMD AMF, through their
//! Media Foundation encoders) and Windows' own, for H.264, HEVC and AV1. The export dialog greys out codecs with
//! none (`Codec::usable`), and the export tries them in order (`EncodeOptions::resolve`).

// The export dialog's choices: not all of them are on screen yet.
#![allow(dead_code)]

use super::Codec;
use std::sync::OnceLock;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct EncoderInfo {
    pub codec: Codec,
    /// On the graphics chip (fast); false: Windows' own, on the processor.
    pub hardware: bool,
    /// What Windows calls it, e.g. "NVIDIA HEVC Encoder MFT".
    pub name: String,
    /// Takes 10-bit pictures (HEVC Main 10, AV1 10-bit).
    pub ten_bit: bool,
}

/// The encoders this PC has, hardware first. Asked of Windows once (it takes a few milliseconds and loads drivers),
/// then remembered; empty elsewhere, or if Windows couldn't say.
pub fn available_encoders() -> Vec<EncoderInfo> {
    static LIST: OnceLock<Vec<EncoderInfo>> = OnceLock::new();
    LIST.get_or_init(|| {
        // On a thread of its own, so the caller's COM set-up (the window's thread has its own) doesn't matter.
        std::thread::Builder::new().name("encoder list".into())
            .spawn(platform::list)
            .ok()
            .and_then(|t| t.join().ok())
            .unwrap_or_default()
    }).clone()
}

/// A short description for the dialog: "NVIDIA HEVC Encoder MFT (graphics chip)".
pub fn describe(e: &EncoderInfo) -> String {
    format!("{} ({})", e.name, if e.hardware { "graphics chip" } else { "processor" })
}

/// Merges what the two lists found (8-bit and 10-bit input) into one entry per encoder, hardware first.
fn merge(eight: Vec<(Codec, bool, String)>, ten: Vec<(Codec, bool, String)>) -> Vec<EncoderInfo> {
    let mut out: Vec<EncoderInfo> = vec![];
    for (codec, hardware, name) in eight {
        if out.iter().any(|e| e.codec == codec && e.hardware == hardware && e.name == name) { continue; }
        let ten_bit = codec.can_be_ten_bit() && ten.iter().any(|(c, h, n)| *c == codec && *h == hardware && *n == name);
        out.push(EncoderInfo { codec, hardware, name, ten_bit });
    }
    out.sort_by_key(|e| (!e.hardware, e.codec as u8));
    out
}

#[cfg(windows)]
mod platform {
    use super::super::windows_media::MfThread;
    use super::{merge, Codec, EncoderInfo};
    use windows::core::{GUID, PWSTR};
    use windows::Win32::Media::MediaFoundation::*;
    use windows::Win32::System::Com::CoTaskMemFree;

    pub(super) fn list() -> Vec<EncoderInfo> {
        let Ok(_mf) = MfThread::new() else { return vec![] };
        let mut eight = vec![];
        let mut ten = vec![];
        for codec in Codec::ALL {
            for hardware in [true, false] {
                eight.extend(find(codec, hardware, &MFVideoFormat_NV12).into_iter().map(|n| (codec, hardware, n)));
                if codec.can_be_ten_bit() {
                    ten.extend(find(codec, hardware, &MFVideoFormat_P010).into_iter().map(|n| (codec, hardware, n)));
                }
            }
        }
        merge(eight, ten)
    }

    fn subtype(codec: Codec) -> GUID {
        match codec { Codec::H264 => MFVideoFormat_H264, Codec::Hevc => MFVideoFormat_HEVC, Codec::Av1 => MFVideoFormat_AV1 }
    }

    /// The names of the encoders that take `input` and write `codec`, on the graphics chip or on the processor.
    fn find(codec: Codec, hardware: bool, input: &GUID) -> Vec<String> {
        let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: *input };
        let output = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: subtype(codec) };
        let flags = if hardware { MFT_ENUM_FLAG_HARDWARE } else { MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT };
        let (mut list, mut count) = (std::ptr::null_mut::<Option<IMFActivate>>(), 0u32);
        let mut names = vec![];
        unsafe {
            if MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags | MFT_ENUM_FLAG_SORTANDFILTER, Some(&input), Some(&output),
                         &mut list, &mut count).is_err() || list.is_null() {
                return names;
            }
            for i in 0..count as usize {
                // Taking each one out of the array releases it when it goes out of scope.
                let Some(activate) = std::ptr::replace(list.add(i), None) else { continue };
                names.push(friendly_name(&activate).unwrap_or_else(|| format!("{} encoder", codec.title())));
            }
            CoTaskMemFree(Some(list as *const _));
        }
        names
    }

    fn friendly_name(a: &IMFActivate) -> Option<String> {
        let (mut text, mut length) = (PWSTR::null(), 0u32);
        unsafe {
            a.GetAllocatedString(&MFT_FRIENDLY_NAME_Attribute, &mut text, &mut length).ok()?;
            let name = text.to_string().ok();
            CoTaskMemFree(Some(text.0 as *const _));
            name.filter(|n| !n.trim().is_empty())
        }
    }
}

#[cfg(not(windows))]
mod platform {
    pub(super) fn list() -> Vec<super::EncoderInfo> { vec![] }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merging_the_lists() {
        let eight = vec![
            (Codec::H264, false, "H264 Encoder MFT".to_string()),
            (Codec::Hevc, true, "NVIDIA HEVC Encoder MFT".to_string()),
            (Codec::H264, true, "NVIDIA H.264 Encoder MFT".to_string()),
            (Codec::H264, true, "NVIDIA H.264 Encoder MFT".to_string()),
        ];
        let ten = vec![(Codec::Hevc, true, "NVIDIA HEVC Encoder MFT".to_string()), (Codec::H264, true, "NVIDIA H.264 Encoder MFT".to_string())];
        let list = merge(eight, ten);
        assert_eq!(list.len(), 3);
        assert!(list[0].hardware && list[1].hardware && !list[2].hardware);
        assert_eq!(list[0].codec, Codec::H264);
        // H.264 never counts as 10-bit, whatever a driver says.
        assert!(!list[0].ten_bit);
        assert!(list[1].ten_bit);
        assert_eq!(describe(&list[2]), "H264 Encoder MFT (processor)");
    }

    #[cfg(not(windows))]
    #[test]
    fn elsewhere_there_are_none() {
        assert!(available_encoders().is_empty());
    }
}
