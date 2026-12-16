import Foundation

// A small zip writer and reader, so a project can travel as one file (ProjectArchive.swift) that any platform can
// open: the Windows app, or an ordinary unzip tool. Plain Foundation, so it is tested on Linux.
//
// - Entries are stored as they are (method 0), or deflated (method 8) when a `ZipDeflateCodec` is given: Foundation
//   has no deflate of its own, the app passes one built on Apple's Compression framework.
// - Large files are streamed, never read whole. ZIP64 is used for any entry or offset at or above 4 GB, and for
//   more than 65 535 entries.
// - Names are UTF-8 with "/" between folders. No data descriptors, no encryption, one disk.

public enum ZipError: Error, Equatable {
    /// Not a zip file, or one cut short.
    case notAZip
    /// Something in it doesn't add up (a size, an offset, a header).
    case damaged(String)
    /// A kind of zip this reader doesn't read (encrypted, split over several disks, an unknown compression).
    case unsupported(String)
    /// The entry's bytes don't match its checksum.
    case checksumMismatch(String)
    /// An entry's name that would land outside the folder it is unpacked in ("../", "/etc"), or is empty.
    case unsafePath(String)
    /// A deflated entry, and no codec was given to inflate it.
    case needsCodec(String)
    /// A source file gave fewer bytes than it had when it was measured (it changed while being written).
    case sourceChanged(String)
    case duplicateEntry(String)
}

/// Raw deflate (RFC 1951, no zlib header) both ways. The app's is `CompressionZipCodec`.
public protocol ZipDeflateCodec: Sendable {
    func deflate(_ data: Data) throws -> Data
    func inflate(_ data: Data, uncompressedSize: Int) throws -> Data
}

public enum ZipMethod: UInt16, Sendable {
    case store = 0
    case deflate = 8
}

/// One entry of a zip, as its central directory lists it.
public struct ZipEntry: Hashable, Sendable {
    public var path: String
    public var method: UInt16
    public var crc32: UInt32
    public var compressedSize: UInt64
    public var uncompressedSize: UInt64
    public var localHeaderOffset: UInt64
    public var flags: UInt16
    public var modified: Date?

    public var isDirectory: Bool { path.hasSuffix("/") }
}

// MARK: - CRC-32

/// CRC-32 (the zip one, polynomial 0xEDB88320), eight bytes at a time so that gigabytes of video don't take long.
public struct CRC32: Sendable {
    public private(set) var value: UInt32 = 0

    public init() {}

    public static func checksum(_ data: Data) -> UInt32 {
        var c = CRC32()
        c.update(data)
        return c.value
    }

    fileprivate static func checkedChecksum(_ data: Data) throws -> UInt32 {
        var crc = CRC32()
        var remaining = data
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let piece = remaining.prefix(ZipWriter.chunk)
            crc.update(piece)
            remaining = remaining.dropFirst(piece.count)
        }
        return crc.value
    }

    /// Eight tables of 256, one after the other: table k gives the CRC of a byte followed by k zero bytes.
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        for k in 1..<8 {
            for i in 0..<256 {
                let prev = t[(k - 1) * 256 + i]
                t[k * 256 + i] = (prev >> 8) ^ t[Int(prev & 0xFF)]
            }
        }
        return t
    }()

    public mutating func update(_ data: Data) {
        var c = ~value
        CRC32.table.withUnsafeBufferPointer { t in
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let n = raw.count
                var i = 0
                while n - i >= 8 {
                    let b0 = UInt32(raw[i]), b1 = UInt32(raw[i + 1]), b2 = UInt32(raw[i + 2]), b3 = UInt32(raw[i + 3])
                    let one = c ^ (b0 | b1 << 8 | b2 << 16 | b3 << 24)
                    var x = t[7 * 256 + Int(one & 0xFF)]
                    x ^= t[6 * 256 + Int((one >> 8) & 0xFF)]
                    x ^= t[5 * 256 + Int((one >> 16) & 0xFF)]
                    x ^= t[4 * 256 + Int(one >> 24)]
                    x ^= t[3 * 256 + Int(raw[i + 4])]
                    x ^= t[2 * 256 + Int(raw[i + 5])]
                    x ^= t[1 * 256 + Int(raw[i + 6])]
                    x ^= t[Int(raw[i + 7])]
                    c = x
                    i += 8
                }
                while i < n {
                    c = t[Int((c ^ UInt32(raw[i])) & 0xFF)] ^ (c >> 8)
                    i += 1
                }
            }
        }
        value = ~c
    }
}

// MARK: - Little-endian bytes

struct ZipBytes {
    var data = Data()

    mutating func u16(_ v: UInt16) { data.append(UInt8(v & 0xFF)); data.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { data.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func u64(_ v: UInt64) { for s in stride(from: 0, to: 64, by: 8) { data.append(UInt8((v >> UInt64(s)) & 0xFF)) } }
    mutating func bytes(_ d: Data) { data.append(d) }
}

struct ZipCursor {
    let data: Data
    var at: Int

    init(_ data: Data, at: Int = 0) { self.data = data; self.at = at }

    var remaining: Int { data.count - at }

    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw ZipError.damaged("header cut short") }
        let i = data.startIndex + at
        at += 2
        return UInt16(data[i]) | UInt16(data[i + 1]) << 8
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw ZipError.damaged("header cut short") }
        var v: UInt32 = 0
        let i = data.startIndex + at
        for k in 0..<4 { v |= UInt32(data[i + k]) << UInt32(8 * k) }
        at += 4
        return v
    }

    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw ZipError.damaged("header cut short") }
        var v: UInt64 = 0
        let i = data.startIndex + at
        for k in 0..<8 { v |= UInt64(data[i + k]) << UInt64(8 * k) }
        at += 8
        return v
    }

    mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw ZipError.damaged("header cut short") }
        let i = data.startIndex + at
        at += n
        return data.subdata(in: i..<(i + n))
    }
}

/// MS-DOS time and date, as zip headers hold them (local time, two-second steps, 1980 onwards).
enum DOSTime {
    static func encode(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year: Int = min(max((c.year ?? 1980) - 1980, 0), 127)
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let month: Int = c.month ?? 1, dayOfMonth: Int = c.day ?? 1
        let time: Int = (hour << 11) | (minute << 5) | (second / 2)
        let day: Int = (year << 9) | (month << 5) | dayOfMonth
        return (UInt16(time), UInt16(day))
    }

    static func decode(time: UInt16, date: UInt16) -> Date? {
        var c = DateComponents()
        c.year = Int(date >> 9) + 1980
        c.month = Int((date >> 5) & 0xF)
        c.day = Int(date & 0x1F)
        c.hour = Int(time >> 11)
        c.minute = Int((time >> 5) & 0x3F)
        c.second = Int(time & 0x1F) * 2
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        return calendar.date(from: c)
    }
}

/// Checks a name found in a zip (or about to be put in one): relative, "/" between folders, no "..", no empty
/// parts. Gives the parts.
public enum ZipPath {
    public static func components(_ path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw ZipError.unsafePath(path)
        }
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // A folder's entry ends in "/".
        if parts.last == "" { parts.removeLast() }
        guard !parts.isEmpty else { throw ZipError.unsafePath(path) }
        for part in parts {
            // A drive letter ("C:") would be a place of its own on Windows.
            guard !part.isEmpty, part != ".", part != "..", !part.contains(":") else { throw ZipError.unsafePath(path) }
        }
        return parts
    }

    public static func isSafe(_ path: String) -> Bool { (try? components(path)) != nil }
}

// MARK: - Writer

/// Writes a zip file entry by entry. `finish()` writes the central directory; until then the file is no zip.
public final class ZipWriter {
    private struct Written {
        var entry: ZipEntry
        var zip64: Bool
    }

    private static let max32 = UInt64(UInt32.max)
    /// Read and written this many bytes at a time.
    static let chunk = 1 << 20

    private let handle: FileHandle
    private let codec: ZipDeflateCodec?
    private var entries: [Written] = []
    private var names: Set<String> = []
    private var offset: UInt64 = 0
    private var finished = false
    /// For tests: every entry as ZIP64, as a file of 4 GB or more would be.
    public var forceZip64 = false
    /// Called with the bytes written so far, after each piece of a large file.
    public var progress: ((UInt64) -> Void)?

    /// Starts a new zip at `url`, replacing what is there.
    public init(url: URL, codec: ZipDeflateCodec? = nil) throws {
        try Task.checkCancellation()
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard let handle = FileHandle(forWritingAtPath: url.path) else { throw CocoaError(.fileWriteUnknown) }
        try handle.truncate(atOffset: 0)
        self.handle = handle
        self.codec = codec
    }

    deinit { try? handle.close() }

    /// Bytes written so far.
    public var bytesWritten: UInt64 { offset }

    /// Adds bytes held in memory; deflated when `compress` and a codec are given and that makes them smaller.
    public func add(path: String, data: Data, compress: Bool = true, modified: Date = Date()) throws {
        try check(path)
        var method = ZipMethod.store
        var body = data
        if compress, let codec, data.count > 64, let packed = try? codec.deflate(data), packed.count < data.count {
            method = .deflate
            body = packed
        }
        let crc = try CRC32.checkedChecksum(data)
        let zip64 = forceZip64 || UInt64(data.count) >= ZipWriter.max32 || UInt64(body.count) >= ZipWriter.max32
        let start = offset
        try write(localHeader(path: path, method: method, crc: crc, compressed: UInt64(body.count),
                              uncompressed: UInt64(data.count), modified: modified, zip64: zip64))
        try write(body)
        record(path: path, method: method, crc: crc, compressed: UInt64(body.count), uncompressed: UInt64(data.count),
               start: start, modified: modified, zip64: zip64)
    }

    /// Adds a file from disk as it is (stored, not deflated: media is compressed already), streamed in pieces.
    /// Cancellation throws between chunks. As for a write error, discard the unfinished archive.
    public func add(path: String, file: URL, modified: Date? = nil) throws {
        try check(path)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let date = modified ?? (attributes[.modificationDate] as? Date) ?? Date()
        let zip64 = forceZip64 || size >= ZipWriter.max32
        let start = offset
        let header = localHeader(path: path, method: .store, crc: 0, compressed: size, uncompressed: size,
                                 modified: date, zip64: zip64)
        try write(header)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var crc = CRC32()
        var left = size
        while left > 0 {
            let piece = try input.read(upToCount: Int(min(UInt64(ZipWriter.chunk), left))) ?? Data()
            guard !piece.isEmpty else { throw ZipError.sourceChanged(path) }
            crc.update(piece)
            try write(piece)
            left -= UInt64(piece.count)
            progress?(offset)
            try Task.checkCancellation()
        }
        // The checksum is known only now: written into the header already on disk (offset 14 in it).
        try handle.seek(toOffset: start + 14)
        var patch = ZipBytes()
        patch.u32(crc.value)
        try handle.write(contentsOf: patch.data)
        try handle.seek(toOffset: offset)
        record(path: path, method: .store, crc: crc.value, compressed: size, uncompressed: size, start: start,
               modified: date, zip64: zip64)
    }

    /// Adds an empty folder's entry ("name/").
    public func addDirectory(path: String, modified: Date = Date()) throws {
        let name = path.hasSuffix("/") ? path : path + "/"
        try check(name)
        let start = offset
        try write(localHeader(path: name, method: .store, crc: 0, compressed: 0, uncompressed: 0, modified: modified,
                              zip64: forceZip64))
        record(path: name, method: .store, crc: 0, compressed: 0, uncompressed: 0, start: start, modified: modified,
               zip64: forceZip64)
    }

    /// Writes the central directory and closes the file.
    public func finish() throws {
        guard !finished else { return }
        try Task.checkCancellation()
        finished = true
        let cdStart = offset
        var cd = ZipBytes()
        for w in entries {
            try Task.checkCancellation()
            let e = w.entry
            let bigOffset = forceZip64 || e.localHeaderOffset >= ZipWriter.max32
            let bigSizes = w.zip64
            var extra = ZipBytes()
            if bigSizes || bigOffset {
                var body = ZipBytes()
                if bigSizes { body.u64(e.uncompressedSize); body.u64(e.compressedSize) }
                if bigOffset { body.u64(e.localHeaderOffset) }
                extra.u16(0x0001)
                extra.u16(UInt16(body.data.count))
                extra.bytes(body.data)
            }
            let name = Data(e.path.utf8)
            let (time, date) = DOSTime.encode(e.modified ?? Date())
            let version: UInt16 = (bigSizes || bigOffset) ? 45 : 20
            cd.u32(0x0201_4B50)
            cd.u16(3 << 8 | version)       // made by: Unix, so the permissions below count
            cd.u16(version)
            cd.u16(e.flags)
            cd.u16(e.method)
            cd.u16(time)
            cd.u16(date)
            cd.u32(e.crc32)
            cd.u32(bigSizes ? UInt32.max : UInt32(e.compressedSize))
            cd.u32(bigSizes ? UInt32.max : UInt32(e.uncompressedSize))
            cd.u16(UInt16(name.count))
            cd.u16(UInt16(extra.data.count))
            cd.u16(0)                     // comment
            cd.u16(0)                     // disk
            cd.u16(0)                     // internal attributes
            let mode: UInt32 = e.isDirectory ? (0o040755 << 16 | 0x10) : (0o100644 << 16)
            cd.u32(mode)
            cd.u32(bigOffset ? UInt32.max : UInt32(e.localHeaderOffset))
            cd.bytes(name)
            cd.bytes(extra.data)
        }
        try write(cd.data)
        let cdSize = UInt64(cd.data.count)
        let count = UInt64(entries.count)
        var end = ZipBytes()
        let needs64 = forceZip64 || count >= 0xFFFF || cdSize >= ZipWriter.max32 || cdStart >= ZipWriter.max32
        if needs64 {
            let record64 = offset
            end.u32(0x0606_4B50)
            end.u64(44)
            end.u16(3 << 8 | 45)
            end.u16(45)
            end.u32(0)
            end.u32(0)
            end.u64(count)
            end.u64(count)
            end.u64(cdSize)
            end.u64(cdStart)
            end.u32(0x0706_4B50)
            end.u32(0)
            end.u64(record64)
            end.u32(1)
        }
        end.u32(0x0605_4B50)
        end.u16(0)
        end.u16(0)
        end.u16(needs64 ? 0xFFFF : UInt16(count))
        end.u16(needs64 ? 0xFFFF : UInt16(count))
        end.u32(needs64 ? UInt32.max : UInt32(cdSize))
        end.u32(needs64 ? UInt32.max : UInt32(cdStart))
        end.u16(0)
        try write(end.data)
        try handle.synchronize()
        try handle.close()
    }

    // MARK: Helpers

    private func check(_ path: String) throws {
        try Task.checkCancellation()
        guard !finished else { throw ZipError.damaged("written after finish") }
        guard path.utf8.count <= UInt16.max else { throw ZipError.unsupported("entry name too long") }
        _ = try ZipPath.components(path)
        guard names.insert(path).inserted else { throw ZipError.duplicateEntry(path) }
    }

    private func localHeader(path: String, method: ZipMethod, crc: UInt32, compressed: UInt64, uncompressed: UInt64,
                             modified: Date, zip64: Bool) -> Data {
        let name = Data(path.utf8)
        let (time, date) = DOSTime.encode(modified)
        var h = ZipBytes()
        h.u32(0x0403_4B50)
        h.u16(zip64 ? 45 : 20)
        h.u16(0x0800)                     // names are UTF-8
        h.u16(method.rawValue)
        h.u16(time)
        h.u16(date)
        h.u32(crc)
        h.u32(zip64 ? UInt32.max : UInt32(compressed))
        h.u32(zip64 ? UInt32.max : UInt32(uncompressed))
        h.u16(UInt16(name.count))
        h.u16(zip64 ? 20 : 0)
        h.bytes(name)
        if zip64 {
            h.u16(0x0001)
            h.u16(16)
            h.u64(uncompressed)
            h.u64(compressed)
        }
        return h.data
    }

    private func record(path: String, method: ZipMethod, crc: UInt32, compressed: UInt64, uncompressed: UInt64,
                        start: UInt64, modified: Date, zip64: Bool) {
        entries.append(Written(entry: ZipEntry(path: path, method: method.rawValue, crc32: crc,
                                               compressedSize: compressed, uncompressedSize: uncompressed,
                                               localHeaderOffset: start, flags: 0x0800, modified: modified),
                               zip64: zip64))
    }

    private func write(_ data: Data) throws {
        var remaining = data
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let piece = remaining.prefix(Self.chunk)
            try handle.write(contentsOf: piece)
            offset += UInt64(piece.count)
            remaining = remaining.dropFirst(piece.count)
        }
    }
}

// MARK: - Reader

/// Reads a zip file's list of entries and unpacks them, one at a time.
public final class ZipReader {
    public let entries: [ZipEntry]
    private let handle: FileHandle
    private let directoryOffset: UInt64
    private let codec: ZipDeflateCodec?
    /// The largest deflated entry read into memory (deflated entries are small: project and side files).
    public var inflateLimit: UInt64 = 512 << 20

    public init(url: URL, codec: ZipDeflateCodec? = nil) throws {
        try Task.checkCancellation()
        guard let handle = FileHandle(forReadingAtPath: url.path) else { throw ZipError.notAZip }
        self.handle = handle
        self.codec = codec
        do {
            (entries, directoryOffset) = try ZipReader.readDirectory(handle, size: handle.seekToEnd())
        } catch {
            try? handle.close()
            throw error
        }
    }

    deinit { try? handle.close() }

    public func entry(_ path: String) -> ZipEntry? { entries.first { $0.path == path } }

    /// An entry's bytes, in memory. For small entries (the project file, a manifest).
    public func data(_ entry: ZipEntry) throws -> Data {
        let start = try dataStart(entry)
        guard entry.compressedSize <= inflateLimit, entry.uncompressedSize <= inflateLimit,
              let byteCount = Int(exactly: entry.uncompressedSize) else {
            throw ZipError.unsupported("entry too large to read into memory: \(entry.path)")
        }
        try handle.seek(toOffset: start)
        let raw = try Self.read(handle, count: entry.compressedSize)
        let out: Data
        switch entry.method {
        case ZipMethod.store.rawValue: out = raw
        case ZipMethod.deflate.rawValue:
            guard let codec else { throw ZipError.needsCodec(entry.path) }
            out = try codec.inflate(raw, uncompressedSize: byteCount)
        default: throw ZipError.unsupported("compression method \(entry.method)")
        }
        try Task.checkCancellation()
        guard UInt64(out.count) == entry.uncompressedSize else { throw ZipError.damaged("wrong size: \(entry.path)") }
        guard try CRC32.checkedChecksum(out) == entry.crc32 else { throw ZipError.checksumMismatch(entry.path) }
        try Task.checkCancellation()
        return out
    }

    /// Unpacks an entry into a file (replacing it), streamed for stored entries. `progress` gets bytes done.
    public func extract(_ entry: ZipEntry, to url: URL, progress: ((UInt64) -> Void)? = nil) throws {
        try Task.checkCancellation()
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if entry.method != ZipMethod.store.rawValue {
            let bytes = try data(entry)
            progress?(entry.uncompressedSize)
            try Task.checkCancellation()
            try bytes.write(to: url, options: .atomic)
            return
        }
        let start = try dataStart(entry)
        // Don't truncate an earlier extraction if this one is cancelled or corrupt.
        let part = url.deletingLastPathComponent().appendingPathComponent(".extract-" + UUID().uuidString)
        guard files.createFile(atPath: part.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? files.removeItem(at: part) }
        guard let out = FileHandle(forWritingAtPath: part.path) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? out.close() }
        try handle.seek(toOffset: start)
        var crc = CRC32()
        var left = entry.compressedSize
        var done: UInt64 = 0
        while left > 0 {
            let piece = try handle.read(upToCount: Int(min(UInt64(ZipWriter.chunk), left))) ?? Data()
            guard !piece.isEmpty else { throw ZipError.damaged("cut short: \(entry.path)") }
            crc.update(piece)
            try out.write(contentsOf: piece)
            left -= UInt64(piece.count)
            done += UInt64(piece.count)
            progress?(done)
            try Task.checkCancellation()
        }
        guard crc.value == entry.crc32 else { throw ZipError.checksumMismatch(entry.path) }
        try out.close()
        try Task.checkCancellation()
        // The temporary file is on the destination volume.
        guard rename(part.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    /// Read bounded in-memory entries and the directory with the same cancellation
    /// granularity as streamed media. FileHandle can return short reads before EOF.
    private static func read(_ handle: FileHandle, count: UInt64) throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(min(count, 16 << 20)))
        var left = count
        while left > 0 {
            try Task.checkCancellation()
            let piece = try handle.read(upToCount: Int(min(UInt64(ZipWriter.chunk), left))) ?? Data()
            guard !piece.isEmpty else { throw ZipError.damaged("cut short") }
            data.append(piece)
            left -= UInt64(piece.count)
        }
        return data
    }

    /// Validate before seeking or adding offsets. ZipEntry is mutable, so repeat
    /// this on access even for a previously validated directory.
    private static func validate(_ entry: ZipEntry, before limit: UInt64) throws {
        guard entry.localHeaderOffset <= limit, limit - entry.localHeaderOffset >= 30,
              entry.compressedSize <= limit - entry.localHeaderOffset - 30,
              entry.uncompressedSize <= UInt64(Int64.max),
              entry.method != ZipMethod.store.rawValue || entry.uncompressedSize == entry.compressedSize else {
            throw ZipError.damaged("bad size or offset: \(entry.path)")
        }
    }

    /// Where an entry's bytes start: after its local header, whose name and extra lengths may differ from the
    /// central directory's.
    private func dataStart(_ entry: ZipEntry) throws -> UInt64 {
        guard entry.flags & 0x1 == 0 else { throw ZipError.unsupported("encrypted entry: \(entry.path)") }
        try Task.checkCancellation()
        try Self.validate(entry, before: directoryOffset)
        try handle.seek(toOffset: entry.localHeaderOffset)
        var c = ZipCursor(try handle.read(upToCount: 30) ?? Data())
        guard try c.u32() == 0x0403_4B50 else { throw ZipError.damaged("no local header: \(entry.path)") }
        c.at = 26
        let nameLength = UInt64(try c.u16())
        let extraLength = UInt64(try c.u16())
        let header = 30 + nameLength + extraLength
        guard header <= directoryOffset - entry.localHeaderOffset - entry.compressedSize else {
            throw ZipError.damaged("cut short: \(entry.path)")
        }
        return entry.localHeaderOffset + header
    }

    private static func readDirectory(_ handle: FileHandle, size: UInt64) throws -> ([ZipEntry], UInt64) {
        guard size >= 22 else { throw ZipError.notAZip }
        let tailLength = min(size, 22 + 0xFFFF)
        try handle.seek(toOffset: size - tailLength)
        let tail = try handle.read(upToCount: Int(tailLength)) ?? Data()
        // The end record is the last one with its signature (a comment could hold the same bytes, but rarely).
        var found: Int?
        var i = tail.count - 22
        while i >= 0 {
            if tail[tail.startIndex + i] == 0x50, tail[tail.startIndex + i + 1] == 0x4B,
               tail[tail.startIndex + i + 2] == 0x05, tail[tail.startIndex + i + 3] == 0x06 {
                found = i
                break
            }
            i -= 1
        }
        guard let eocd = found else { throw ZipError.notAZip }
        var c = ZipCursor(tail, at: eocd + 4)
        let disk = try c.u16(), cdDisk = try c.u16()
        _ = try c.u16()
        var count = UInt64(try c.u16())
        var cdSize = UInt64(try c.u32())
        var cdStart = UInt64(try c.u32())
        let eocdOffset = size - tailLength + UInt64(eocd)
        var directoryEnd = eocdOffset
        // Older archives may contain exactly 65,535 files without ZIP64.
        let directoryTouchesEnd = cdStart <= eocdOffset && cdSize == eocdOffset - cdStart
        if (count == 0xFFFF && !directoryTouchesEnd) || cdSize == 0xFFFF_FFFF || cdStart == 0xFFFF_FFFF {
            // ZIP64: the locator sits right before the end record.
            guard eocdOffset >= 20 else { throw ZipError.damaged("no ZIP64 locator") }
            try handle.seek(toOffset: eocdOffset - 20)
            var l = ZipCursor(try handle.read(upToCount: 20) ?? Data())
            guard try l.u32() == 0x0706_4B50 else { throw ZipError.damaged("no ZIP64 locator") }
            _ = try l.u32()
            let recordOffset = try l.u64()
            let locator = eocdOffset - 20
            guard recordOffset <= locator, locator - recordOffset >= 56 else {
                throw ZipError.damaged("bad ZIP64 record offset")
            }
            directoryEnd = recordOffset
            try handle.seek(toOffset: recordOffset)
            var r = ZipCursor(try handle.read(upToCount: 56) ?? Data())
            guard try r.u32() == 0x0606_4B50 else { throw ZipError.damaged("no ZIP64 end record") }
            let length = try r.u64()
            guard length >= 44, length <= locator - recordOffset - 12 else {
                throw ZipError.damaged("bad ZIP64 record size")
            }
            r.at = 16
            let disk64 = try r.u32(), cdDisk64 = try r.u32()
            guard disk64 == 0, cdDisk64 == 0 else { throw ZipError.unsupported("split over several disks") }
            _ = try r.u64()
            count = try r.u64()
            cdSize = try r.u64()
            cdStart = try r.u64()
        } else {
            guard disk == 0, cdDisk == 0 else { throw ZipError.unsupported("split over several disks") }
        }
        guard cdStart <= directoryEnd, cdSize <= directoryEnd - cdStart,
              cdSize <= 256 << 20, count <= cdSize / 46 else { throw ZipError.damaged("bad central directory") }
        try handle.seek(toOffset: cdStart)
        let cd = try read(handle, count: cdSize)
        var r = ZipCursor(cd)
        var out: [ZipEntry] = []
        out.reserveCapacity(Int(min(count, 100_000)))
        for _ in 0..<count {
            try Task.checkCancellation()
            guard try r.u32() == 0x0201_4B50 else { throw ZipError.damaged("bad central directory entry") }
            _ = try r.u16()
            _ = try r.u16()
            let flags = try r.u16()
            let method = try r.u16()
            let time = try r.u16(), date = try r.u16()
            let crc = try r.u32()
            var compressed = UInt64(try r.u32())
            var uncompressed = UInt64(try r.u32())
            let nameLength = Int(try r.u16()), extraLength = Int(try r.u16()), commentLength = Int(try r.u16())
            _ = try r.u16()
            _ = try r.u16()
            _ = try r.u32()
            var local = UInt64(try r.u32())
            let nameData = try r.bytes(nameLength)
            let extra = try r.bytes(extraLength)
            _ = try r.bytes(commentLength)
            // Old tools may not set the UTF-8 flag; their names are almost always plain ASCII, which reads the same.
            let path = String(decoding: nameData, as: UTF8.self)
            var e = ZipCursor(extra)
            while e.remaining >= 4 {
                let id = try e.u16(), length = Int(try e.u16())
                let body = try e.bytes(length)
                guard id == 0x0001 else { continue }
                var z = ZipCursor(body)
                if uncompressed == 0xFFFF_FFFF { uncompressed = try z.u64() }
                if compressed == 0xFFFF_FFFF { compressed = try z.u64() }
                if local == 0xFFFF_FFFF { local = try z.u64() }
            }
            let entry = ZipEntry(path: path, method: method, crc32: crc, compressedSize: compressed,
                                 uncompressedSize: uncompressed, localHeaderOffset: local, flags: flags,
                                 modified: DOSTime.decode(time: time, date: date))
            try validate(entry, before: cdStart)
            out.append(entry)
        }
        return (out, cdStart)
    }
}
