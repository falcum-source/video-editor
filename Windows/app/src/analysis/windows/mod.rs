//! The Windows side of the analyses: Media Foundation reading pictures and sound and writing H.264
//! (`reader`, `writer`, `proxy`), and the desktop speech recogniser (`sapi`). Kept apart from src/media so the
//! player's decoders are left alone; these run on the analyses' own background threads, one file at a time.

pub mod proxy;
pub mod reader;
pub mod sapi;
pub mod writer;

use editor_core::Time;
use std::cell::Cell;
use std::path::Path;
use std::sync::Once;
use windows::Win32::Media::MediaFoundation::{MFStartup, MFSTARTUP_FULL, MF_VERSION};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

use super::job::AnalysisError;

/// Undoes this thread's COM set-up when the thread ends.
struct ComThread(Cell<bool>);

impl Drop for ComThread {
    fn drop(&mut self) {
        if self.0.get() {
            // SAFETY: balances the successful CoInitializeEx made on this same thread.
            unsafe { CoUninitialize() }
        }
    }
}

thread_local! {
    static COM: ComThread = const { ComThread(Cell::new(false)) };
}

static MF_STARTED: Once = Once::new();

/// Makes COM and Media Foundation usable on the calling thread (cheap after the first call on a thread).
pub fn ensure() {
    COM.with(|c| {
        if !c.0.get() {
            // SAFETY: plain COM set-up; S_OK and S_FALSE both need a matching CoUninitialize, which Drop does.
            let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
            if hr.is_ok() { c.0.set(true); }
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

/// Media Foundation counts in 100 ns steps; the model in flicks (705 600 000 a second, 70.56 per step).
pub fn time_from_hns(hns: i64) -> Time { Time((hns as i128 * 7056 / 100) as i64) }
pub fn hns_from_time(t: Time) -> i64 { (t.0 as i128 * 100 / 7056) as i64 }

pub fn pack(hi: u32, lo: u32) -> u64 { ((hi as u64) << 32) | lo as u64 }
pub fn unpack(v: u64) -> (u32, u32) { ((v >> 32) as u32, v as u32) }

/// A Windows failure as an analysis error naming the file.
pub fn unreadable(path: &Path) -> impl Fn(windows::core::Error) -> AnalysisError + '_ {
    move |e| AnalysisError::Unreadable(format!("Couldn't read {}: {}", path.display(), e.message()))
}

pub fn failed(what: &'static str) -> impl Fn(windows::core::Error) -> AnalysisError {
    move |e| AnalysisError::Failed(format!("{what}: {}", e.message()))
}
