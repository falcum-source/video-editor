import Foundation

/// Forward interleaved PCM staged for a reverse read. Preserve track offsets
/// and overlap without allocating an entire recording's worth of silence.
struct ReverseAudioScratch {
    static let chunk: Int64 = 65_536
    private let output: FileHandle
    private let total: Int64
    private let frameBytes: Int
    private var decoded = false
    private(set) var written: Int64 = 0

    init(output: FileHandle, total: Int64, channels: Int) throws {
        guard (1...8).contains(channels) else { throw CocoaError(.fileReadCorruptFile) }
        frameBytes = channels * MemoryLayout<Float>.size
        guard total > 0, total <= Int64.max / Int64(frameBytes) else { throw CocoaError(.fileReadCorruptFile) }
        self.output = output
        self.total = total
    }

    mutating func append(_ data: Data, at frame: Int64) throws {
        guard !data.isEmpty, data.count.isMultiple(of: frameBytes) else { throw CocoaError(.fileReadCorruptFile) }
        decoded = true
        let count = Int64(data.count / frameBytes)
        // A whole packet can be preroll, an overlap or beyond the trimmed picture.
        guard frame < total, frame > written - count else { return }
        try silence(until: frame)
        let skip = written - frame
        let keep = min(count - skip, total - written)
        try output.write(contentsOf: data.dropFirst(Int(skip) * frameBytes).prefix(Int(keep) * frameBytes))
        written += keep
    }

    mutating func finish() throws {
        guard decoded else { throw CocoaError(.fileReadCorruptFile) }
        try silence(until: total)
    }

    private mutating func silence(until end: Int64) throws {
        guard written < end else { return }
        let zeros = Data(count: Int(min(Self.chunk, end - written)) * frameBytes)
        while written < end {
            try Task.checkCancellation()
            let frames = min(Self.chunk, end - written)
            try output.write(contentsOf: zeros.prefix(Int(frames) * frameBytes))
            written += frames
        }
    }
}
