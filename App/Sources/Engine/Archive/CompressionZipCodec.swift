import Compression
import EditorCore
import Foundation

/// Deflate for the core's zip writer and reader (Zip.swift), from Apple's Compression framework. Its "zlib" is raw
/// deflate (RFC 1951, no header), which is exactly what a zip entry holds. Used for the small files of an archive
/// (the project, transcripts, LUTs); media is stored as it is.
struct CompressionZipCodec: ZipDeflateCodec {
    enum Failure: Error { case failed }

    func deflate(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        // If deflate can't make it a little smaller than this, storing it is better anyway.
        let capacity = data.count
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(d, capacity, s, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw Failure.failed }
        out.count = written
        return out
    }

    func inflate(_ data: Data, uncompressedSize: Int) throws -> Data {
        guard uncompressedSize > 0 else { return Data() }
        var out = Data(count: uncompressedSize)
        let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, uncompressedSize, s, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        // A short result is damage; the zip reader's checksum catches the rest.
        guard written == uncompressedSize else { throw Failure.failed }
        return out
    }
}
