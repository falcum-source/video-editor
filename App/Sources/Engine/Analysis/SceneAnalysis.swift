import CoreVideo
import EditorCore
import Foundation

/// Reads a video file's frames very small for scene edit detection: each frame's colours as a histogram, into a
/// `SceneSignal` (Core's SceneDetection.swift decides where the cuts are). Runs on the calling thread; stops when
/// the calling task is cancelled.
enum SceneAnalysis {
    /// The frames' longer side in pixels: enough to tell shots apart, cheap to count.
    static let readingSize: CGFloat = 64

    /// Every frame of a stretch of the media, in order.
    static func read(_ reader: FrameReader, mediaID: UUID, range: TimeRange, progress: (Double) -> Void) throws -> SceneSignal {
        var builder = SceneSignalBuilder(mediaID: mediaID, range: range)
        try reader.forEachFrame(in: range, includePreroll: true) { frame in
            guard let at = SceneRead.sampleTime(frame.time, duration: frame.duration, in: range) else { return true }
            let bins = histogram(frame.buffer)
            guard !bins.isEmpty else { throw FrameReader.Failure.unreadable }
            builder.add(time: at, histogram: bins)
            progress(VisionAnalysis.fraction(at, in: range))
            return true
        }
        guard builder.frameCount > 0 else { throw FrameReader.Failure.unreadable }
        progress(1)
        return builder.finish()
    }

    /// A BGRA frame's colours: for each quarter of the picture (so two shots with the same colours in different
    /// places still differ), how many pixels fall in each of 4 × 4 × 4 colour boxes. 256 counts; empty when the
    /// buffer can't be read.
    static func histogram(_ buffer: CVPixelBuffer) -> [Float] {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var bins = [Float](repeating: 0, count: 256)
        for y in 0..<height {
            let row = bytes + y * rowBytes
            let half = y < height / 2 ? 0 : 128
            for x in 0..<width {
                let p = row + x * 4   // blue, green, red, alpha
                let box = (Int(p[2]) >> 6) * 16 + (Int(p[1]) >> 6) * 4 + (Int(p[0]) >> 6)
                bins[half + (x < width / 2 ? 0 : 64) + box] += 1
            }
        }
        return bins
    }
}

/// The scene signals of media files, read once each: kept in memory and saved in the project's analysis folder
/// (`scenes-<media id>.json`), so a new sensitivity, or the same file used again, needs no reading. Used from the
/// main thread.
final class SceneLibrary {
    static let shared = SceneLibrary()

    private var signals: [URL: SceneSignal] = [:]

    static func fileName(_ mediaID: UUID) -> String { "scenes-\(mediaID.uuidString).json" }

    /// The signal read for a media file, if any (memory first, else its file in `folder`).
    func signal(for mediaID: UUID, in folder: URL) -> SceneSignal? {
        let url = folder.appendingPathComponent(SceneLibrary.fileName(mediaID))
        if let known = signals[url] { return known }
        guard let data = try? Data(contentsOf: url),
              let signal = try? JSONDecoder().decode(SceneSignal.self, from: data),
              signal.format <= SceneSignal.currentFormat, signal.mediaID == mediaID else { return nil }
        signals[url] = signal
        return signal
    }

    /// Keeps a signal (in place of an older one of the same media) and writes it to `folder`.
    func save(_ signal: SceneSignal, in folder: URL, encoded: Data? = nil) throws {
        signals[folder.appendingPathComponent(Self.fileName(signal.mediaID))] = signal
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try encoded ?? JSONEncoder().encode(signal)
        try data.write(to: folder.appendingPathComponent(SceneLibrary.fileName(signal.mediaID)), options: .atomic)
    }

    /// Forgets what is in memory (the files stay).
    func forget(_ mediaID: UUID, in folder: URL) {
        signals[folder.appendingPathComponent(Self.fileName(mediaID))] = nil
    }
}
