import AVFoundation
import CoreVideo
import CryptoKit
import EditorCore

/// Reads a recording for "Find highlights" (Core: Highlights.swift): its sound streams a buffer at a time into
/// `HighlightAudioAnalyzer` (an hour is never held whole), and with a watched region its frames a few a second into
/// `HighlightVideoAccumulator`. Runs on the calling thread: call it off the main thread.
enum HighlightAnalysis {
    /// Frames handed over a second when the picture is read (every frame is still decoded).
    static let framesPerSecond = 8.0
    /// The frames' longer side: small for motion only, larger when a region (the kill feed's text) is watched.
    static func readingSize(region: HighlightRegion?) -> CGFloat { region == nil ? 64 : 256 }

    /// One sound track's features, read at `AnalysisSignal.standardRate`, the channels averaged. nil when it
    /// can't be read or the read was cancelled. `length`: how long the file plays, for the progress.
    static func sound(_ asset: AVAsset, track: AVAssetTrack, length: Time, tracksPitch: Bool,
                      cancel: AnalysisCancelFlag, progress: (Double) -> Void) -> HighlightAudioFeatures? {
        guard !cancel.isCancelled, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let rate = AnalysisSignal.standardRate
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let total = max(0.001, length.seconds)
        var analyzer: HighlightAudioAnalyzer?
        var channels = 0
        var outRate = rate
        var scratch: [Float] = [], mono: [Float] = []
        var clock = HighlightClock()
        let silence = [Float](repeating: 0, count: 4096)
        var lastReport = -1.0
        while let buffer = output.copyNextSampleBuffer() {
            // A hot device: wait (PerformanceMonitor.swift).
            BackgroundWork.shared.waitWhilePaused { cancel.isCancelled }
            if cancel.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            if channels == 0 {
                guard let format = CMSampleBufferGetFormatDescription(buffer),
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      basic.mSampleRate > 0, basic.mChannelsPerFrame > 0 else { return nil }
                channels = Int(basic.mChannelsPerFrame)
                outRate = basic.mSampleRate
                analyzer = HighlightAudioAnalyzer(sampleRate: outRate, tracksPitch: tracksPitch)
            }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let status: OSStatus = scratch.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                                  destination: base)
            }
            guard status == kCMBlockBufferNoErr, count.isMultiple(of: channels) else { return nil }
            let frames = count / channels
            mono.removeAll(keepingCapacity: true)
            if channels == 1 {
                mono.append(contentsOf: scratch[0..<frames])
            } else {
                let scale = 1 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += scratch[f * channels + c] }
                    mono.append(sum * scale)
                }
            }
            for i in mono.indices where !mono[i].isFinite { mono[i] = 0 }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard pts.isNumeric, let alignment = clock.align(start: pts.seconds, frames: frames,
                                                             rate: outRate, length: total) else { return nil }
            var gap = alignment.gap
            while gap > 0 {
                guard !cancel.isCancelled else { reader.cancelReading(); return nil }
                let n = min(gap, silence.count)
                silence.withUnsafeBufferPointer { analyzer?.add(UnsafeBufferPointer(rebasing: $0[..<n])) }
                gap -= n
            }
            mono.withUnsafeBufferPointer { analyzer?.add(UnsafeBufferPointer(rebasing: $0[alignment.samples])) }
            let done = Double(clock.position) / outRate / total
            if done - lastReport >= 0.01 { lastReport = done; progress(min(1, done)) }
        }
        guard !cancel.isCancelled, reader.status == .completed, clock.position > 0, let analyzer else { return nil }
        progress(1)
        return analyzer.finish()
    }

    /// The picture's motion (and the region's change, when one is watched), from frames a few a second. Throws
    /// when it can't be read; stops when the calling task is cancelled.
    static func picture(_ reader: FrameReader, duration: Time, region: HighlightRegion?,
                        progress: (Double) -> Void) throws -> HighlightVideoFeatures {
        var accumulator = HighlightVideoAccumulator()
        let whole = TimeRange(start: .zero, duration: duration)
        let seconds = max(0, Int(duration.seconds.rounded(.up)))
        var lastReport = -1.0
        try reader.forEachFrame(in: whole, every: Time(seconds: 1 / framesPerSecond)) { frame in
            let histogram = SceneAnalysis.histogram(frame.buffer)
            if let region, let grey = grey(frame.buffer, region: region) {
                accumulator.add(time: frame.time, histogram: histogram, region: grey.luma, regionWidth: grey.width)
            } else {
                accumulator.add(time: frame.time, histogram: histogram)
            }
            let done = VisionAnalysis.fraction(frame.time, in: whole)
            if done - lastReport >= 0.005 { lastReport = done; progress(done) }
            return true
        }
        progress(1)
        return accumulator.finish(seconds: seconds)
    }

    /// The region of a BGRA frame in grey (Rec. 601 weights), row by row, with its width.
    static func grey(_ buffer: CVPixelBuffer, region: HighlightRegion) -> (luma: [UInt8], width: Int)? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let bounds = region.pixelBounds(width: width, height: height)
        var out: [UInt8] = []
        out.reserveCapacity(bounds.x.count * bounds.y.count)
        for y in bounds.y {
            let row = bytes + y * rowBytes
            for x in bounds.x {
                let p = row + x * 4   // blue, green, red, alpha
                let red: Int = Int(p[2]) * 77
                let green: Int = Int(p[1]) * 150
                let blue: Int = Int(p[0]) * 29
                let luma: Int = (red + green + blue) >> 8
                out.append(UInt8(luma))
            }
        }
        return (out, bounds.x.count)
    }
}

/// The highlight signals of media files, read once each: kept in memory and saved in the project's analysis folder
/// (`highlights-<media id>.json`), so new settings, weights or a fresh transcript need no reading. Used from the main
/// thread.
final class HighlightLibrary {
    static let shared = HighlightLibrary()

    // Keep the public signal fields intact for archives. Old scans lacked
    // source identity and used concatenated sample times; do not rank them.
    private struct Record: Codable, Sendable {
        let signals: HighlightSignals
        let source: String?
        private enum Keys: String, CodingKey { case highlightSource }

        init(_ signals: HighlightSignals, source: String?) {
            self.signals = signals
            self.source = source
        }

        init(from decoder: Decoder) throws {
            signals = try HighlightSignals(from: decoder)
            source = try decoder.container(keyedBy: Keys.self).decodeIfPresent(String.self, forKey: .highlightSource)
        }

        func encode(to encoder: Encoder) throws {
            try signals.encode(to: encoder)
            var container = encoder.container(keyedBy: Keys.self)
            try container.encodeIfPresent(source, forKey: .highlightSource)
        }
    }

    private var records: [URL: Record] = [:]

    static func source(_ entry: MediaLibrary.Loaded, action: Int) -> String? {
        guard let identity = entry.fileIdentity else { return nil }
        let ids = entry.streams.map { String($0.trackID) }.joined(separator: ",")
        let key = "\(identity.renderToken)|\(ids)|\(action)"
        return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    private static func read(_ mediaID: UUID, at url: URL) -> Record? {
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.signals.format <= HighlightSignals.currentFormat,
              record.signals.mediaID == mediaID else { return nil }
        return record
    }

    @MainActor
    func load(_ mediaID: UUID, in folder: URL, source: String) async -> HighlightSignals? {
        let url = folder.appendingPathComponent(Self.fileName(mediaID))
        if let record = records[url] { return record.source == source ? record.signals : nil }
        let record = await Task.detached(priority: .utility) { Self.read(mediaID, at: url) }.value
        guard let record, record.source == source, !Task.isCancelled else { return nil }
        records[url] = record
        return record.signals
    }

    @MainActor
    func keep(_ found: HighlightSignals, in folder: URL, source: String) async {
        let url = folder.appendingPathComponent(Self.fileName(found.mediaID))
        let record = Record(found, source: source)
        records[url] = record
        // Large JSON arrays should not interrupt the preview. The RAM copy
        // stays usable if writing the optional cache fails.
        await Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(record) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }.value
    }

    static func fileName(_ mediaID: UUID) -> String { "highlights-\(mediaID.uuidString).json" }

    /// The signals read for a media file, if any (memory first, else its file in `folder`).
    func signals(for mediaID: UUID, in folder: URL, source: String? = nil) -> HighlightSignals? {
        let url = folder.appendingPathComponent(Self.fileName(mediaID))
        guard let record = records[url] ?? Self.read(mediaID, at: url),
              source == nil || record.source == source else { return nil }
        records[url] = record
        return record.signals
    }

    /// Keeps signals (in place of older ones of the same media) and writes them to `folder`.
    func save(_ found: HighlightSignals, in folder: URL) throws {
        records[folder.appendingPathComponent(Self.fileName(found.mediaID))] = Record(found, source: nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(found)
        try data.write(to: folder.appendingPathComponent(HighlightLibrary.fileName(found.mediaID)), options: .atomic)
    }

    /// Forgets what is in memory (the files stay).
    func forget(_ mediaID: UUID, in folder: URL) {
        records[folder.appendingPathComponent(Self.fileName(mediaID))] = nil
    }
}
