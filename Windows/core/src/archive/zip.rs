//! A small zip writer and reader, as Core/Sources/EditorCore/Archive/Zip.swift, so a project travels as one file
//! (project_archive.rs) that both apps and any unzip tool open.
//!
//! - Entries are stored as they are (method 0), or deflated (method 8) when a `ZipDeflateCodec` is given: the core
//!   has no deflate of its own, the app passes one.
//! - Large files are streamed, never read whole. ZIP64 is used for any entry or offset at or above 4 GB, and for
//!   more than 65 535 entries.
//! - Names are UTF-8 with "/" between folders. No data descriptors, no encryption, one disk.
//! - Times in headers are MS-DOS times. The Swift side writes the device's local time; here they are UTC, as the core
//!   knows no time zones (a zip's times are only shown, never relied on).

use super::date;
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ZipError {
    /// Not a zip file, or one cut short.
    NotAZip,
    /// Something in it doesn't add up (a size, an offset, a header).
    Damaged(String),
    /// A kind of zip this reader doesn't read (encrypted, split over several disks, an unknown compression).
    Unsupported(String),
    /// The entry's bytes don't match its checksum.
    ChecksumMismatch(String),
    /// An entry's name that would land outside the folder it is unpacked in ("../", "/etc"), or is empty.
    UnsafePath(String),
    /// A deflated entry, and no codec was given to inflate it.
    NeedsCodec(String),
    /// A source file gave fewer bytes than it had when it was measured (it changed while being written).
    SourceChanged(String),
    DuplicateEntry(String),
    /// Reading or writing a file failed.
    Io(String),
}

impl std::fmt::Display for ZipError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "{self:?}") }
}
impl std::error::Error for ZipError {}
impl From<std::io::Error> for ZipError {
    fn from(e: std::io::Error) -> Self { ZipError::Io(e.to_string()) }
}

pub type ZipResult<T> = Result<T, ZipError>;

/// Raw deflate (RFC 1951, no zlib header) both ways.
pub trait ZipDeflateCodec: Send + Sync {
    fn deflate(&self, data: &[u8]) -> Result<Vec<u8>, String>;
    fn inflate(&self, data: &[u8], uncompressed_size: usize) -> Result<Vec<u8>, String>;
}

pub const METHOD_STORE: u16 = 0;
pub const METHOD_DEFLATE: u16 = 8;

/// One entry of a zip, as its central directory lists it.
#[derive(Clone, Debug, PartialEq)]
pub struct ZipEntry {
    pub path: String,
    pub method: u16,
    pub crc32: u32,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub local_header_offset: u64,
    pub flags: u16,
    /// Seconds since 1970 (UTC), as the header's MS-DOS time reads.
    pub modified: Option<f64>,
}

impl ZipEntry {
    pub fn is_directory(&self) -> bool { self.path.ends_with('/') }
}

// MARK: - CRC-32

/// CRC-32 (the zip one, polynomial 0xEDB88320), eight bytes at a time.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Crc32 {
    pub value: u32,
}

fn crc_table() -> &'static [u32; 2048] {
    static TABLE: std::sync::OnceLock<[u32; 2048]> = std::sync::OnceLock::new();
    TABLE.get_or_init(|| {
        // Eight tables of 256: table k gives the CRC of a byte followed by k zero bytes.
        let mut t = [0u32; 2048];
        for (i, slot) in t.iter_mut().take(256).enumerate() {
            let mut c = i as u32;
            for _ in 0..8 { c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 }; }
            *slot = c;
        }
        for k in 1..8 {
            for i in 0..256 {
                let prev = t[(k - 1) * 256 + i];
                t[k * 256 + i] = (prev >> 8) ^ t[(prev & 0xFF) as usize];
            }
        }
        t
    })
}

impl Crc32 {
    pub fn new() -> Crc32 { Crc32::default() }

    pub fn checksum(data: &[u8]) -> u32 {
        let mut c = Crc32::new();
        c.update(data);
        c.value
    }

    pub fn update(&mut self, data: &[u8]) {
        let t = crc_table();
        let mut c = !self.value;
        let mut chunks = data.chunks_exact(8);
        for b in &mut chunks {
            let one = c ^ u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
            c = t[7 * 256 + (one & 0xFF) as usize]
                ^ t[6 * 256 + ((one >> 8) & 0xFF) as usize]
                ^ t[5 * 256 + ((one >> 16) & 0xFF) as usize]
                ^ t[4 * 256 + (one >> 24) as usize]
                ^ t[3 * 256 + b[4] as usize]
                ^ t[2 * 256 + b[5] as usize]
                ^ t[256 + b[6] as usize]
                ^ t[b[7] as usize];
        }
        for &b in chunks.remainder() { c = t[((c ^ b as u32) & 0xFF) as usize] ^ (c >> 8); }
        self.value = !c;
    }
}

// MARK: - Little-endian bytes

#[derive(Default)]
struct Bytes(Vec<u8>);

impl Bytes {
    fn u16(&mut self, v: u16) { self.0.extend_from_slice(&v.to_le_bytes()); }
    fn u32(&mut self, v: u32) { self.0.extend_from_slice(&v.to_le_bytes()); }
    fn u64(&mut self, v: u64) { self.0.extend_from_slice(&v.to_le_bytes()); }
    fn bytes(&mut self, d: &[u8]) { self.0.extend_from_slice(d); }
}

struct Cursor<'a> {
    data: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8], at: usize) -> Self { Cursor { data, at } }
    fn remaining(&self) -> usize { self.data.len().saturating_sub(self.at) }
    fn take(&mut self, n: usize) -> ZipResult<&'a [u8]> {
        if self.remaining() < n { return Err(ZipError::Damaged("header cut short".into())); }
        let out = &self.data[self.at..self.at + n];
        self.at += n;
        Ok(out)
    }
    fn u16(&mut self) -> ZipResult<u16> { let b = self.take(2)?; Ok(u16::from_le_bytes([b[0], b[1]])) }
    fn u32(&mut self) -> ZipResult<u32> { let b = self.take(4)?; Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]])) }
    fn u64(&mut self) -> ZipResult<u64> {
        let b = self.take(8)?;
        let mut a = [0u8; 8];
        a.copy_from_slice(b);
        Ok(u64::from_le_bytes(a))
    }
}

/// MS-DOS time and date, as zip headers hold them (two-second steps, 1980 onwards).
fn dos_encode(seconds: f64) -> (u16, u16) {
    let (y, mo, d, h, mi, s) = date::civil(seconds);
    let year = (y - 1980).clamp(0, 127);
    let time = (h << 11) | (mi << 5) | (s / 2);
    let day = (year << 9) | (mo << 5) | d;
    (time as u16, day as u16)
}

fn dos_decode(time: u16, day: u16) -> Option<f64> {
    let (y, mo, d) = ((day >> 9) as i64 + 1980, ((day >> 5) & 0xF) as i64, (day & 0x1F) as i64);
    let (h, mi, s) = ((time >> 11) as i64, ((time >> 5) & 0x3F) as i64, (time & 0x1F) as i64 * 2);
    if !(1..=12).contains(&mo) || d < 1 { return None; }
    Some((date::days_from_civil(y, mo, d) * 86_400 + h * 3600 + mi * 60 + s) as f64)
}

/// Checks a name found in a zip (or about to be put in one): relative, "/" between folders, no "..", no empty parts.
pub fn path_components(path: &str) -> ZipResult<Vec<String>> {
    let unsafe_path = || ZipError::UnsafePath(path.to_string());
    if path.is_empty() || path.starts_with('/') || path.contains('\\') || path.contains('\0') { return Err(unsafe_path()); }
    let mut parts: Vec<String> = path.split('/').map(String::from).collect();
    // A folder's entry ends in "/".
    if parts.last().is_some_and(|p| p.is_empty()) { parts.pop(); }
    if parts.is_empty() { return Err(unsafe_path()); }
    for part in &parts {
        // A drive letter ("C:") would be a place of its own on Windows.
        if part.is_empty() || part == "." || part == ".." || part.contains(':') { return Err(unsafe_path()); }
    }
    Ok(parts)
}

pub fn path_is_safe(path: &str) -> bool { path_components(path).is_ok() }

fn now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

// MARK: - Writer

const MAX32: u64 = u32::MAX as u64;
/// Read and written this many bytes at a time.
pub const CHUNK: usize = 1 << 20;

struct Written {
    entry: ZipEntry,
    zip64: bool,
}

/// Writes a zip file entry by entry. `finish()` writes the central directory; until then the file is no zip.
pub struct ZipWriter {
    file: File,
    codec: Option<Box<dyn ZipDeflateCodec>>,
    entries: Vec<Written>,
    names: HashSet<String>,
    offset: u64,
    finished: bool,
    /// For tests: every entry as ZIP64, as a file of 4 GB or more would be.
    pub force_zip64: bool,
    /// Called with the bytes written so far, after each piece of a large file.
    pub progress: Option<Box<dyn FnMut(u64)>>,
}

impl ZipWriter {
    /// Starts a new zip at `path`, replacing what is there.
    pub fn create(path: &Path, codec: Option<Box<dyn ZipDeflateCodec>>) -> ZipResult<ZipWriter> {
        let file = File::create(path)?;
        Ok(ZipWriter { file, codec, entries: vec![], names: HashSet::new(), offset: 0, finished: false,
            force_zip64: false, progress: None })
    }

    /// Bytes written so far.
    pub fn bytes_written(&self) -> u64 { self.offset }

    /// Adds bytes held in memory; deflated when `compress` and a codec are given and that makes them smaller.
    pub fn add_data(&mut self, path: &str, data: &[u8], compress: bool, modified: Option<f64>) -> ZipResult<()> {
        self.check(path)?;
        let modified = modified.unwrap_or_else(now);
        let mut method = METHOD_STORE;
        let mut packed: Option<Vec<u8>> = None;
        if compress && data.len() > 64 {
            if let Some(Ok(p)) = self.codec.as_ref().map(|c| c.deflate(data)) {
                if p.len() < data.len() { method = METHOD_DEFLATE; packed = Some(p); }
            }
        }
        let body: &[u8] = packed.as_deref().unwrap_or(data);
        let crc = Crc32::checksum(data);
        let zip64 = self.force_zip64 || data.len() as u64 >= MAX32 || body.len() as u64 >= MAX32;
        let start = self.offset;
        let header = local_header(path, method, crc, body.len() as u64, data.len() as u64, modified, zip64);
        self.write(&header)?;
        self.write(body)?;
        self.record(path, method, crc, body.len() as u64, data.len() as u64, start, modified, zip64);
        Ok(())
    }

    /// Adds a file from disk as it is (stored, not deflated: media is compressed already), streamed in pieces.
    pub fn add_file(&mut self, path: &str, file: &Path, modified: Option<f64>) -> ZipResult<()> {
        self.check(path)?;
        let meta = fs::metadata(file)?;
        let size = meta.len();
        let date = modified.unwrap_or_else(|| {
            meta.modified().ok().and_then(|m| m.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64())
                .unwrap_or_else(now)
        });
        let zip64 = self.force_zip64 || size >= MAX32;
        let start = self.offset;
        self.write(&local_header(path, METHOD_STORE, 0, size, size, date, zip64))?;
        let mut input = File::open(file)?;
        let mut crc = Crc32::new();
        let mut left = size;
        let mut buf = vec![0u8; CHUNK];
        while left > 0 {
            let want = (CHUNK as u64).min(left) as usize;
            let n = input.read(&mut buf[..want])?;
            if n == 0 { return Err(ZipError::SourceChanged(path.into())); }
            crc.update(&buf[..n]);
            self.write(&buf[..n])?;
            left -= n as u64;
            let at = self.offset;
            if let Some(p) = self.progress.as_mut() { p(at); }
        }
        // The checksum is known only now: written into the header already on disk (offset 14 in it).
        self.file.seek(SeekFrom::Start(start + 14))?;
        self.file.write_all(&crc.value.to_le_bytes())?;
        self.file.seek(SeekFrom::Start(self.offset))?;
        self.record(path, METHOD_STORE, crc.value, size, size, start, date, zip64);
        Ok(())
    }

    /// Adds an empty folder's entry ("name/").
    pub fn add_directory(&mut self, path: &str, modified: Option<f64>) -> ZipResult<()> {
        let name = if path.ends_with('/') { path.to_string() } else { format!("{path}/") };
        self.check(&name)?;
        let modified = modified.unwrap_or_else(now);
        let start = self.offset;
        let z = self.force_zip64;
        self.write(&local_header(&name, METHOD_STORE, 0, 0, 0, modified, z))?;
        self.record(&name, METHOD_STORE, 0, 0, 0, start, modified, z);
        Ok(())
    }

    /// Writes the central directory and closes the file.
    pub fn finish(&mut self) -> ZipResult<()> {
        if self.finished { return Ok(()); }
        self.finished = true;
        let cd_start = self.offset;
        let mut cd = Bytes::default();
        for w in &self.entries {
            let e = &w.entry;
            let big_offset = self.force_zip64 || e.local_header_offset >= MAX32;
            let big_sizes = w.zip64;
            let mut extra = Bytes::default();
            if big_sizes || big_offset {
                let mut body = Bytes::default();
                if big_sizes { body.u64(e.uncompressed_size); body.u64(e.compressed_size); }
                if big_offset { body.u64(e.local_header_offset); }
                extra.u16(0x0001);
                extra.u16(body.0.len() as u16);
                extra.bytes(&body.0);
            }
            let name = e.path.as_bytes();
            let (time, day) = dos_encode(e.modified.unwrap_or_else(now));
            let version: u16 = if big_sizes || big_offset { 45 } else { 20 };
            cd.u32(0x0201_4B50);
            cd.u16((3 << 8) | version); // made by: Unix, so the permissions below count
            cd.u16(version);
            cd.u16(e.flags);
            cd.u16(e.method);
            cd.u16(time);
            cd.u16(day);
            cd.u32(e.crc32);
            cd.u32(if big_sizes { u32::MAX } else { e.compressed_size as u32 });
            cd.u32(if big_sizes { u32::MAX } else { e.uncompressed_size as u32 });
            cd.u16(name.len() as u16);
            cd.u16(extra.0.len() as u16);
            cd.u16(0); // comment
            cd.u16(0); // disk
            cd.u16(0); // internal attributes
            let mode: u32 = if e.is_directory() { (0o040755 << 16) | 0x10 } else { 0o100644 << 16 };
            cd.u32(mode);
            cd.u32(if big_offset { u32::MAX } else { e.local_header_offset as u32 });
            cd.bytes(name);
            cd.bytes(&extra.0);
        }
        self.write(&cd.0)?;
        let cd_size = cd.0.len() as u64;
        let count = self.entries.len() as u64;
        let mut end = Bytes::default();
        let needs64 = self.force_zip64 || count > 0xFFFF || cd_size >= MAX32 || cd_start >= MAX32;
        if needs64 {
            let record64 = self.offset;
            end.u32(0x0606_4B50);
            end.u64(44);
            end.u16((3 << 8) | 45);
            end.u16(45);
            end.u32(0);
            end.u32(0);
            end.u64(count);
            end.u64(count);
            end.u64(cd_size);
            end.u64(cd_start);
            end.u32(0x0706_4B50);
            end.u32(0);
            end.u64(record64);
            end.u32(1);
        }
        end.u32(0x0605_4B50);
        end.u16(0);
        end.u16(0);
        end.u16(if needs64 { 0xFFFF } else { count as u16 });
        end.u16(if needs64 { 0xFFFF } else { count as u16 });
        end.u32(if needs64 { u32::MAX } else { cd_size as u32 });
        end.u32(if needs64 { u32::MAX } else { cd_start as u32 });
        end.u16(0);
        self.write(&end.0)?;
        self.file.sync_all()?;
        Ok(())
    }

    fn check(&mut self, path: &str) -> ZipResult<()> {
        if self.finished { return Err(ZipError::Damaged("written after finish".into())); }
        path_components(path)?;
        if !self.names.insert(path.to_string()) { return Err(ZipError::DuplicateEntry(path.into())); }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn record(&mut self, path: &str, method: u16, crc: u32, compressed: u64, uncompressed: u64, start: u64,
              modified: f64, zip64: bool) {
        self.entries.push(Written {
            entry: ZipEntry { path: path.into(), method, crc32: crc, compressed_size: compressed,
                uncompressed_size: uncompressed, local_header_offset: start, flags: 0x0800, modified: Some(modified) },
            zip64,
        });
    }

    fn write(&mut self, data: &[u8]) -> ZipResult<()> {
        if data.is_empty() { return Ok(()); }
        self.file.write_all(data)?;
        self.offset += data.len() as u64;
        Ok(())
    }
}

fn local_header(path: &str, method: u16, crc: u32, compressed: u64, uncompressed: u64, modified: f64, zip64: bool) -> Vec<u8> {
    let name = path.as_bytes();
    let (time, day) = dos_encode(modified);
    let mut h = Bytes::default();
    h.u32(0x0403_4B50);
    h.u16(if zip64 { 45 } else { 20 });
    h.u16(0x0800); // names are UTF-8
    h.u16(method);
    h.u16(time);
    h.u16(day);
    h.u32(crc);
    h.u32(if zip64 { u32::MAX } else { compressed as u32 });
    h.u32(if zip64 { u32::MAX } else { uncompressed as u32 });
    h.u16(name.len() as u16);
    h.u16(if zip64 { 20 } else { 0 });
    h.bytes(name);
    if zip64 {
        h.u16(0x0001);
        h.u16(16);
        h.u64(uncompressed);
        h.u64(compressed);
    }
    h.0
}

// MARK: - Reader

/// Reads a zip file's list of entries and unpacks them, one at a time.
pub struct ZipReader {
    pub entries: Vec<ZipEntry>,
    file: std::cell::RefCell<File>,
    file_size: u64,
    codec: Option<Box<dyn ZipDeflateCodec>>,
    /// The largest deflated entry read into memory (deflated entries are small: project and side files).
    pub inflate_limit: u64,
}

fn read_at(file: &mut File, offset: u64, n: usize) -> ZipResult<Vec<u8>> {
    file.seek(SeekFrom::Start(offset))?;
    let mut buf = Vec::with_capacity(n);
    file.take(n as u64).read_to_end(&mut buf)?;
    Ok(buf)
}

impl ZipReader {
    pub fn open(path: &Path, codec: Option<Box<dyn ZipDeflateCodec>>) -> ZipResult<ZipReader> {
        let mut file = File::open(path).map_err(|_| ZipError::NotAZip)?;
        let file_size = file.seek(SeekFrom::End(0))?;
        let entries = Self::read_directory(&mut file, file_size)?;
        Ok(ZipReader { entries, file: std::cell::RefCell::new(file), file_size, codec, inflate_limit: 512 << 20 })
    }

    pub fn entry(&self, path: &str) -> Option<&ZipEntry> { self.entries.iter().find(|e| e.path == path) }

    /// An entry's bytes, in memory. For small entries (the project file, a manifest).
    pub fn data(&self, entry: &ZipEntry) -> ZipResult<Vec<u8>> {
        let start = self.data_start(entry)?;
        if entry.compressed_size > self.inflate_limit || entry.uncompressed_size > self.inflate_limit {
            return Err(ZipError::Unsupported(format!("entry too large to read into memory: {}", entry.path)));
        }
        let raw = read_at(&mut self.file.borrow_mut(), start, entry.compressed_size as usize)?;
        if raw.len() as u64 != entry.compressed_size { return Err(ZipError::Damaged(format!("cut short: {}", entry.path))); }
        let out = match entry.method {
            METHOD_STORE => raw,
            METHOD_DEFLATE => {
                let codec = self.codec.as_ref().ok_or_else(|| ZipError::NeedsCodec(entry.path.clone()))?;
                codec.inflate(&raw, entry.uncompressed_size as usize).map_err(ZipError::Damaged)?
            }
            m => return Err(ZipError::Unsupported(format!("compression method {m}"))),
        };
        if out.len() as u64 != entry.uncompressed_size { return Err(ZipError::Damaged(format!("wrong size: {}", entry.path))); }
        if Crc32::checksum(&out) != entry.crc32 { return Err(ZipError::ChecksumMismatch(entry.path.clone())); }
        Ok(out)
    }

    /// Unpacks an entry into a file (replacing it), streamed for stored entries. `progress` gets bytes done.
    pub fn extract(&self, entry: &ZipEntry, to: &Path, mut progress: Option<&mut dyn FnMut(u64)>) -> ZipResult<()> {
        if let Some(parent) = to.parent() { fs::create_dir_all(parent)?; }
        if entry.method != METHOD_STORE {
            let data = self.data(entry)?;
            let temp = to.with_extension("partial");
            fs::write(&temp, data)?;
            fs::rename(&temp, to)?;
            if let Some(p) = progress.as_mut() { p(entry.uncompressed_size); }
            return Ok(());
        }
        let start = self.data_start(entry)?;
        let result = (|| -> ZipResult<()> {
            let mut out = File::create(to)?;
            let mut file = self.file.borrow_mut();
            file.seek(SeekFrom::Start(start))?;
            let mut crc = Crc32::new();
            let mut left = entry.compressed_size;
            let mut done = 0u64;
            let mut buf = vec![0u8; CHUNK];
            while left > 0 {
                let want = (CHUNK as u64).min(left) as usize;
                let n = file.read(&mut buf[..want])?;
                if n == 0 { return Err(ZipError::Damaged(format!("cut short: {}", entry.path))); }
                crc.update(&buf[..n]);
                out.write_all(&buf[..n])?;
                left -= n as u64;
                done += n as u64;
                if let Some(p) = progress.as_mut() { p(done); }
            }
            if crc.value != entry.crc32 { return Err(ZipError::ChecksumMismatch(entry.path.clone())); }
            Ok(())
        })();
        if result.is_err() { let _ = fs::remove_file(to); }
        result
    }

    /// Where an entry's bytes start: after its local header, whose name and extra lengths may differ from the
    /// central directory's.
    fn data_start(&self, entry: &ZipEntry) -> ZipResult<u64> {
        if entry.flags & 0x1 != 0 { return Err(ZipError::Unsupported(format!("encrypted entry: {}", entry.path))); }
        if entry.local_header_offset + 30 > self.file_size { return Err(ZipError::Damaged(format!("bad offset: {}", entry.path))); }
        let head = read_at(&mut self.file.borrow_mut(), entry.local_header_offset, 30)?;
        let mut c = Cursor::new(&head, 0);
        if c.u32()? != 0x0403_4B50 { return Err(ZipError::Damaged(format!("no local header: {}", entry.path))); }
        c.at = 26;
        let name_length = c.u16()? as u64;
        let extra_length = c.u16()? as u64;
        let start = entry.local_header_offset + 30 + name_length + extra_length;
        if start + entry.compressed_size > self.file_size { return Err(ZipError::Damaged(format!("cut short: {}", entry.path))); }
        Ok(start)
    }

    fn read_directory(file: &mut File, size: u64) -> ZipResult<Vec<ZipEntry>> {
        if size < 22 { return Err(ZipError::NotAZip); }
        let tail_length = size.min(22 + 0xFFFF);
        let tail = read_at(file, size - tail_length, tail_length as usize)?;
        // The end record is the last one with its signature (a comment could hold the same bytes, but rarely).
        let eocd = (0..=tail.len() - 22).rev().find(|&i| tail[i..i + 4] == [0x50, 0x4B, 0x05, 0x06]).ok_or(ZipError::NotAZip)?;
        let mut c = Cursor::new(&tail, eocd + 4);
        let disk = c.u16()?;
        let cd_disk = c.u16()?;
        c.u16()?;
        let mut count = c.u16()? as u64;
        let mut cd_size = c.u32()? as u64;
        let mut cd_start = c.u32()? as u64;
        let eocd_offset = size - tail_length + eocd as u64;
        if count == 0xFFFF || cd_size == 0xFFFF_FFFF || cd_start == 0xFFFF_FFFF {
            // ZIP64: the locator sits right before the end record.
            if eocd_offset < 20 { return Err(ZipError::Damaged("no ZIP64 locator".into())); }
            let loc = read_at(file, eocd_offset - 20, 20)?;
            let mut l = Cursor::new(&loc, 0);
            if l.u32()? != 0x0706_4B50 { return Err(ZipError::Damaged("no ZIP64 locator".into())); }
            l.u32()?;
            let record_offset = l.u64()?;
            if record_offset + 56 > size { return Err(ZipError::Damaged("bad ZIP64 record offset".into())); }
            let rec = read_at(file, record_offset, 56)?;
            let mut r = Cursor::new(&rec, 0);
            if r.u32()? != 0x0606_4B50 { return Err(ZipError::Damaged("no ZIP64 end record".into())); }
            r.at = 16;
            let (disk64, cd_disk64) = (r.u32()?, r.u32()?);
            if disk64 != 0 || cd_disk64 != 0 { return Err(ZipError::Unsupported("split over several disks".into())); }
            r.u64()?;
            count = r.u64()?;
            cd_size = r.u64()?;
            cd_start = r.u64()?;
        } else if disk != 0 || cd_disk != 0 {
            return Err(ZipError::Unsupported("split over several disks".into()));
        }
        if cd_start + cd_size > size || cd_size > 256 << 20 { return Err(ZipError::Damaged("bad central directory".into())); }
        let cd = read_at(file, cd_start, cd_size as usize)?;
        if cd.len() as u64 != cd_size { return Err(ZipError::Damaged("central directory cut short".into())); }
        let mut r = Cursor::new(&cd, 0);
        let mut out = Vec::with_capacity(count.min(100_000) as usize);
        for _ in 0..count {
            if r.u32()? != 0x0201_4B50 { return Err(ZipError::Damaged("bad central directory entry".into())); }
            r.u16()?;
            r.u16()?;
            let flags = r.u16()?;
            let method = r.u16()?;
            let time = r.u16()?;
            let day = r.u16()?;
            let crc = r.u32()?;
            let mut compressed = r.u32()? as u64;
            let mut uncompressed = r.u32()? as u64;
            let name_length = r.u16()? as usize;
            let extra_length = r.u16()? as usize;
            let comment_length = r.u16()? as usize;
            r.u16()?;
            r.u16()?;
            r.u32()?;
            let mut local = r.u32()? as u64;
            let name = r.take(name_length)?;
            let extra = r.take(extra_length)?;
            r.take(comment_length)?;
            // Old tools may not set the UTF-8 flag; their names are almost always plain ASCII, which reads the same.
            let path = String::from_utf8_lossy(name).into_owned();
            let mut e = Cursor::new(extra, 0);
            while e.remaining() >= 4 {
                let id = e.u16()?;
                let length = e.u16()? as usize;
                let body = e.take(length)?;
                if id != 0x0001 { continue; }
                let mut z = Cursor::new(body, 0);
                if uncompressed == 0xFFFF_FFFF { uncompressed = z.u64()?; }
                if compressed == 0xFFFF_FFFF { compressed = z.u64()?; }
                if local == 0xFFFF_FFFF { local = z.u64()?; }
            }
            out.push(ZipEntry { path, method, crc32: crc, compressed_size: compressed, uncompressed_size: uncompressed,
                local_header_offset: local, flags, modified: dos_decode(time, day) });
        }
        Ok(out)
    }
}
