//! "Get the cutout models": an optional download of what Remove background needs (Windows/cutout), only when the
//! person asks for it, from a fixed list of addresses, each file checked against its SHA-256 before it is kept.
//! Nothing is bundled with the app and nothing is fetched on its own.
//!
//! What can be fetched: BEN2 Base (PramaLLC, MIT) from Hugging Face at a fixed commit, and ONNX Runtime with
//! DirectML (Microsoft, MIT) and DirectML itself (Microsoft's DirectML licence: free to use and pass on with apps on
//! Windows, not open source) from NuGet, at the versions the Windows check tests. SAM 2.1's graphs aren't published
//! as files by Meta: the `SAM 2.1 models` workflow makes them from Meta's SAM 2.1 (Apache 2.0) with
//! Windows/cutout/models/export_sam2.py and publishes them as this repository's release asset.
//!
//! The speech set (for automatic captions, analysis/whisper) is OpenAI's Whisper large-v3-turbo (MIT, OpenAI), as
//! converted to ONNX by onnx-community on Hugging Face (half floats; that repository carries no licence of its own,
//! so the model's MIT licence is the one that applies), at a fixed commit, with the same ONNX Runtime and DirectML.
//! It also has WeSpeaker's ResNet34 speaker model (analysis/speakers: who says each word): weights CC BY 4.0,
//! trained on VoxCeleb2 (CC BY 4.0), WeSpeaker's code Apache 2.0.

use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// One download: where from, what it must be, and what is kept of it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Download {
    pub title: &'static str,
    pub url: &'static str,
    pub sha256: &'static str,
    pub size: u64,
    pub licence: &'static str,
    /// Files taken out of the download (a NuGet package is a zip): (path inside, name kept). Empty: the file itself,
    /// kept as `keep_as`.
    pub extract: &'static [(&'static str, &'static str)],
    pub keep_as: &'static str,
}

/// Whether the app offers the download at all (the owner agreed on Dec 16, 2026).
pub const OFFERED: bool = true;

pub const DOWNLOADS: [Download; 4] = [
    Download {
        title: "SAM 2.1 Tiny (chooses and follows the subject)",
        url: "https://github.com/falcum-source/video-editor/releases/download/models-sam2.1-tiny/sam2.1-tiny-onnx.zip",
        sha256: "6afbe03e86e5579a93a77139368aa4a8970a749e7e2c57561e1b89cc12dcd244",
        size: 217_717_076,
        licence: "Apache 2.0 (Meta); made from Meta's release by Windows/cutout/models/export_sam2.py",
        // A name ending in / takes the whole folder.
        extract: &[("sam2/", "sam2/")],
        keep_as: "",
    },
    Download {
        title: "BEN2 Base (draws the edge: hair, fur, motion blur)",
        url: "https://huggingface.co/PramaLLC/BEN2/resolve/e48a20765fb421d19dcdb0bf3cc61e802ca5ec8f/BEN2_Base.onnx",
        sha256: "22cea62108ff53b7ccc20f7a008bf30494228d84b1687f29ecbe76936a998101",
        size: 222_932_053,
        licence: "MIT (PramaLLC)",
        extract: &[],
        keep_as: "BEN2_Base.onnx",
    },
    Download {
        title: "ONNX Runtime 1.24.4 with DirectML (runs the models)",
        url: "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime.directml/1.24.4/microsoft.ml.onnxruntime.directml.1.24.4.nupkg",
        sha256: "57e9f11b73437bef7a309496135d4c1f96b1a8e9ddba60013fa27bfc1d788681",
        size: 12_458_649,
        licence: "MIT (Microsoft)",
        extract: &[("runtimes/win-x64/native/onnxruntime.dll", "onnxruntime.dll"),
                   ("runtimes/win-x64/native/onnxruntime_providers_shared.dll", "onnxruntime_providers_shared.dll")],
        keep_as: "",
    },
    Download {
        title: "DirectML 1.15.4 (the models on the graphics card)",
        url: "https://api.nuget.org/v3-flatcontainer/microsoft.ai.directml/1.15.4/microsoft.ai.directml.1.15.4.nupkg",
        sha256: "4e7cb7ddce8cf837a7a75dc029209b520ca0101470fcdf275c1f49736a3615b9",
        size: 202_292_617,
        licence: "Microsoft DirectML licence (free to use and pass on with Windows apps; not open source)",
        extract: &[("bin/x64-win/DirectML.dll", "DirectML.dll")],
        keep_as: "",
    },
];


/// The folder the downloads go to.
/// Whisper large-v3-turbo for automatic captions, with the runtime it needs (the last two of `DOWNLOADS`).
pub const SPEECH: [Download; 7] = [
    Download {
        title: "Whisper large-v3-turbo: hearing (encoder)",
        url: "https://huggingface.co/onnx-community/whisper-large-v3-turbo/resolve/360ebcde2559d60bb474678be3c1de9ef347d01a/onnx/encoder_model_fp16.onnx",
        sha256: "fdadc70836e6b028fd5e580417c312208dad073d2d01e509e2d127c1373399d8",
        size: 1_274_342_603,
        licence: "MIT (OpenAI); ONNX by onnx-community",
        extract: &[],
        keep_as: "whisper/encoder_model_fp16.onnx",
    },
    Download {
        title: "Whisper large-v3-turbo: words (decoder)",
        url: "https://huggingface.co/onnx-community/whisper-large-v3-turbo/resolve/360ebcde2559d60bb474678be3c1de9ef347d01a/onnx/decoder_model_merged_fp16.onnx",
        sha256: "fdf10afca73a0c7bf87286cfb96cf7028a9edbc9bb02512509a526f95b126c9d",
        size: 344_227_339,
        licence: "MIT (OpenAI); ONNX by onnx-community",
        extract: &[],
        keep_as: "whisper/decoder_model_merged_fp16.onnx",
    },
    Download {
        title: "Whisper's vocabulary",
        url: "https://huggingface.co/onnx-community/whisper-large-v3-turbo/resolve/360ebcde2559d60bb474678be3c1de9ef347d01a/vocab.json",
        sha256: "e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387",
        size: 1_036_558,
        licence: "MIT (OpenAI)",
        extract: &[],
        keep_as: "whisper/vocab.json",
    },
    Download {
        title: "Whisper's special tokens",
        url: "https://huggingface.co/onnx-community/whisper-large-v3-turbo/resolve/360ebcde2559d60bb474678be3c1de9ef347d01a/added_tokens.json",
        sha256: "3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0",
        size: 34_648,
        licence: "MIT (OpenAI)",
        extract: &[],
        keep_as: "whisper/added_tokens.json",
    },
    Download {
        title: "WeSpeaker ResNet34: who is speaking",
        url: "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/resolve/f0c48c298fd835726c27956a5d617bad7115627e/voxceleb_resnet34_LM.onnx",
        sha256: "7bb2f06e9df17cdf1ef14ee8a15ab08ed28e8d0ef5054ee135741560df2ec068",
        size: 26_530_309,
        licence: "CC BY 4.0 (WeSpeaker; trained on VoxCeleb2, CC BY 4.0); WeSpeaker's code Apache 2.0",
        extract: &[],
        keep_as: "speakers/voxceleb_resnet34_LM.onnx",
    },
    DOWNLOADS[2],
    DOWNLOADS[3],
];

/// What the models window offers: Remove background's models, or automatic captions' Whisper.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Set { #[default] Cutout, Speech }

impl Set {
    pub fn downloads(self) -> &'static [Download] { match self { Set::Cutout => &DOWNLOADS, Set::Speech => &SPEECH } }
    pub fn title(self) -> &'static str { match self { Set::Cutout => "Get the cutout models", Set::Speech => "Get Whisper for automatic captions" } }
}

pub fn models_folder() -> PathBuf {
    dirs::data_local_dir().unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Models")
}

/// Whether a download's files are all in the folder already.
pub fn is_present(d: &Download, folder: &Path) -> bool {
    if d.extract.is_empty() { return folder.join(d.keep_as).is_file(); }
    d.extract.iter().all(|(_, name)| match name.strip_suffix('/') {
        Some(dir) => folder.join(dir).join("sam2_encoder.onnx").is_file(),
        None => folder.join(name).is_file(),
    })
}

fn agent() -> ureq::Agent {
    use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
    ureq::Agent::config_builder()
        .user_agent("DestinovaStudio-models")
        .tls_config(TlsConfig::builder().provider(TlsProvider::NativeTls).root_certs(RootCerts::PlatformVerifier).build())
        .timeout_connect(Some(Duration::from_secs(20)))
        .timeout_recv_response(Some(Duration::from_secs(60)))
        .build()
        .into()
}

/// Streams `reader` into `out`, hashing it; stops past `expected` bytes. Gives the SHA-256 in hex.
pub fn copy_hashing(reader: &mut dyn Read, out: &mut dyn Write, expected: u64, cancel: &Cancel, progress: &mut dyn FnMut(u64)) -> AnalysisResult<String> {
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut done = 0u64;
    loop {
        cancel.check()?;
        let n = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(AnalysisError::Failed(format!("The download stopped ({e}). Try again."))),
        };
        done += n as u64;
        if done > expected { return Err(AnalysisError::Failed("The download is bigger than expected: it wasn't kept.".into())); }
        hash.update(&buf[..n]);
        out.write_all(&buf[..n]).map_err(|e| AnalysisError::Failed(format!("Couldn't save the download ({e}).")))?;
        progress(done);
    }
    Ok(hash.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Keeps a checked download: the file itself, or the named files taken out of it.
pub fn keep(d: &Download, downloaded: &Path, folder: &Path) -> AnalysisResult<()> {
    let failed = |e: String| AnalysisError::Failed(e);
    if d.extract.is_empty() {
        let target = folder.join(d.keep_as);
        if let Some(parent) = target.parent() { std::fs::create_dir_all(parent).map_err(|e| failed(e.to_string()))?; }
        let _ = std::fs::remove_file(&target);
        return std::fs::rename(downloaded, &target).or_else(|_| std::fs::copy(downloaded, &target).map(|_| ()))
            .map_err(|e| failed(format!("Couldn't keep {} ({e}).", d.keep_as)));
    }
    let file = std::fs::File::open(downloaded).map_err(|e| failed(e.to_string()))?;
    let mut zip = zip::ZipArchive::new(file).map_err(|e| failed(format!("The package can't be opened ({e}).")))?;
    for (inside, name) in d.extract {
        if inside.ends_with('/') {
            let names: Vec<String> = zip.file_names().filter_map(|n| n.ok().map(|n| n.to_string())).filter(|n| n.starts_with(inside) && !n.ends_with('/')).collect();
            if names.is_empty() { return Err(failed(format!("{inside} isn't in the package."))); }
            for n in names {
                let mut entry = zip.by_name(&n).map_err(|e| failed(e.to_string()))?;
                let target = folder.join(name).join(&n[inside.len()..]);
                if let Some(parent) = target.parent() { std::fs::create_dir_all(parent).map_err(|e| failed(e.to_string()))?; }
                let part = target.with_extension("partial");
                let mut out = std::fs::File::create(&part).map_err(|e| failed(e.to_string()))?;
                std::io::copy(&mut entry, &mut out).map_err(|e| failed(e.to_string()))?;
                drop(out);
                let _ = std::fs::remove_file(&target);
                std::fs::rename(&part, &target).map_err(|e| failed(format!("Couldn't keep {n} ({e}).")))?;
            }
            continue;
        }
        let mut entry = zip.by_name(inside).map_err(|_| failed(format!("{inside} isn't in the package.")))?;
        let part = folder.join(format!("{name}.partial"));
        let mut out = std::fs::File::create(&part).map_err(|e| failed(e.to_string()))?;
        std::io::copy(&mut entry, &mut out).map_err(|e| failed(e.to_string()))?;
        drop(out);
        let target = folder.join(name);
        let _ = std::fs::remove_file(&target);
        std::fs::rename(&part, &target).map_err(|e| failed(format!("Couldn't keep {name} ({e}).")))?;
    }
    let _ = std::fs::remove_file(downloaded);
    Ok(())
}

/// Downloads what isn't in `folder` yet, checking each file; progress over all the bytes. Gives how many were fetched.
pub fn download_missing(folder: PathBuf, set: Set) -> Job<usize> {
    Job::spawn("get the models", move |cancel, progress| {
        std::fs::create_dir_all(&folder).map_err(|e| AnalysisError::Failed(format!("Couldn't make {} ({e}).", folder.display())))?;
        let wanted: Vec<&Download> = set.downloads().iter().filter(|d| !is_present(d, &folder)).collect();
        let total: u64 = wanted.iter().map(|d| d.size).sum::<u64>().max(1);
        let mut before = 0u64;
        for d in &wanted {
            let mut resp = agent().get(d.url).call()
                .map_err(|e| AnalysisError::Failed(format!("Couldn't download {} ({e}). Check the internet connection.", d.title)))?;
            let mut reader = resp.body_mut().with_config().limit(d.size + 1).reader();
            let part = folder.join(format!("download-{}.partial", &d.sha256[..12]));
            let mut out = std::io::BufWriter::new(std::fs::File::create(&part).map_err(|e| AnalysisError::Failed(e.to_string()))?);
            let got = copy_hashing(&mut reader, &mut out, d.size, cancel, &mut |n| progress((before + n) as f64 / total as f64));
            drop(out);
            let got = match got { Ok(h) => h, Err(e) => { let _ = std::fs::remove_file(&part); return Err(e); } };
            if got != d.sha256 {
                let _ = std::fs::remove_file(&part);
                return Err(AnalysisError::Failed(format!("{} didn't match its checksum, so it wasn't kept. Try again later.", d.title)));
            }
            keep(d, &part, &folder)?;
            before += d.size;
        }
        Ok(wanted.len())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_download_is_hashed_and_a_wrong_size_refused() {
        let data = b"hello models".to_vec();
        let mut out = vec![];
        let hash = copy_hashing(&mut &data[..], &mut out, 100, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(hash, "f81c95454b7b559bef877e667f65b20ee5ca326720da10d6ce359f3a5c5166b6");
        assert_eq!(out, data);
        assert!(copy_hashing(&mut &data[..], &mut vec![], 5, &Cancel::new(), &mut |_| {}).is_err());
    }

    #[test]
    fn a_package_s_files_are_kept_by_name() {
        let folder = std::env::temp_dir().join(format!("destinova-models-{}", editor_core::Id::new()));
        std::fs::create_dir_all(&folder).unwrap();
        let package = folder.join("p.nupkg");
        {
            let mut w = zip::ZipWriter::new(std::fs::File::create(&package).unwrap());
            w.start_file("runtimes/win-x64/native/onnxruntime.dll", zip::write::SimpleFileOptions::default()).unwrap();
            w.write_all(b"runtime").unwrap();
            w.start_file("runtimes/win-x64/native/onnxruntime_providers_shared.dll", zip::write::SimpleFileOptions::default()).unwrap();
            w.write_all(b"shared").unwrap();
            w.finish().unwrap();
        }
        let d = DOWNLOADS.iter().find(|d| d.title.starts_with("ONNX Runtime")).unwrap();
        assert!(!is_present(d, &folder));
        keep(d, &package, &folder).unwrap();
        assert!(is_present(d, &folder));
        assert_eq!(std::fs::read(folder.join("onnxruntime.dll")).unwrap(), b"runtime");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_folder_in_a_package_is_kept_whole() {
        let folder = std::env::temp_dir().join(format!("destinova-models-{}", editor_core::Id::new()));
        std::fs::create_dir_all(&folder).unwrap();
        let package = folder.join("sam2.zip");
        {
            let mut w = zip::ZipWriter::new(std::fs::File::create(&package).unwrap());
            w.add_directory("sam2/", zip::write::SimpleFileOptions::default()).unwrap();
            for name in ["sam2/sam2_encoder.onnx", "sam2/sam2_memory_attention.onnx"] {
                w.start_file(name, zip::write::SimpleFileOptions::default()).unwrap();
                w.write_all(name.as_bytes()).unwrap();
            }
            w.finish().unwrap();
        }
        let d = DOWNLOADS.iter().find(|d| d.title.starts_with("SAM 2.1")).unwrap();
        assert!(!is_present(d, &folder));
        keep(d, &package, &folder).unwrap();
        assert!(is_present(d, &folder));
        assert_eq!(std::fs::read(folder.join("sam2/sam2_memory_attention.onnx")).unwrap(), b"sam2/sam2_memory_attention.onnx");
        let _ = std::fs::remove_dir_all(folder);
    }
}
