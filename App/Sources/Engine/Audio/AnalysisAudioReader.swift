import AVFoundation
import EditorCore

/// A flag a background read checks between buffers; set from any thread.
final class AnalysisCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Reads a media file's sound for analysis (beats, sync by sound): a selected sound track, resampled by the reader
/// to `AnalysisSignal.standardRate`. Music keeps stereo sections that cancel in the usual average. Call it off the
/// main thread.
enum AnalysisAudioReader {
    /// nil when the file has no sound, can't be read, or the read was cancelled. `progress` gets 0…1 as it reads.
    /// `length`: the imported playable duration, which can end before the audio track does.
    static func read(_ asset: AVAsset, track: AVAssetTrack, length: Time, rate: Double = AnalysisSignal.standardRate,
                     range: TimeRange? = nil, mix: AnalysisMix = .average,
                     cancel: AnalysisCancelFlag, progress: (Double) -> Void) -> AnalysisSignal? {
        guard !cancel.isCancelled, let reader = try? AVAssetReader(asset: asset) else { return nil }
        if let range { reader.timeRange = range.cm }
        // Float samples at the analysis rate; the channel count is the file's (averaged here, so a 5.1 or
        // 4-channel file needs no channel layout from us).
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
        var mono: [Float] = []
        guard rate.isFinite, rate > 0, let capacity = Int(exactly: (total * rate).rounded(.down)) else { return nil }
        mono.reserveCapacity(capacity + (range == nil ? 0 : 1024))
        var channels = 0
        var outRate = rate
        var music: MusicAnalysisMix?
        var scratch: [Float] = []
        var lastReport = -1.0
        while let buffer = output.copyNextSampleBuffer() {
            // A hot device: wait (PerformanceMonitor.swift).
            BackgroundWork.shared.waitWhilePaused { cancel.isCancelled }
            if cancel.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  basic.mSampleRate.isFinite, basic.mSampleRate > 0, basic.mChannelsPerFrame > 0 else { return nil }
            if channels == 0 {
                channels = Int(basic.mChannelsPerFrame)
                outRate = basic.mSampleRate
                if channels == 2, mix == .music { music = MusicAnalysisMix(rate: outRate) }
            }
            // Never reinterpret a format change as extra frames of the original track.
            let bytes = CMBlockBufferGetDataLength(block)
            guard channels == Int(basic.mChannelsPerFrame), outRate == basic.mSampleRate,
                  bytes.isMultiple(of: channels * MemoryLayout<Float>.size) else { return nil }
            let count = bytes / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let status: OSStatus = scratch.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                                  destination: base)
            }
            guard status == kCMBlockBufferNoErr else { return nil }
            let frames = count / channels
            // Remix and sync use media time. A secondary track can start
            // late or have gaps. Never collapse those holes or count codec
            // preroll as song time. Range reads have their own local clock.
            var accepted = 0..<frames
            if range == nil {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                guard let alignment = AnalysisSampleAlignment(pts: pts, rate: outRate, length: total,
                                                              written: mono.count, frames: frames) else { return nil }
                var gap = alignment.gap
                while gap > 0 {
                    guard !cancel.isCancelled else { reader.cancelReading(); return nil }
                    let batch = min(gap, 4096)
                    mono.append(contentsOf: repeatElement(0, count: batch))
                    gap -= batch
                }
                accepted = alignment.accepted
            }
            if channels == 1 {
                mono.append(contentsOf: scratch[accepted])
            } else if music != nil {
                music?.append(scratch, frames: accepted, to: &mono)
            } else {
                let scale = 1 / Float(channels)
                for f in accepted {
                    var sum: Float = 0
                    for c in 0..<channels { sum += scratch[f * channels + c] }
                    mono.append(sum * scale)
                }
            }
            let done = Double(mono.count) / outRate / total
            if done - lastReport >= 0.01 { lastReport = done; progress(min(1, done)) }
        }
        guard !cancel.isCancelled, reader.status == .completed, channels > 0 else { return nil }
        music?.finish(&mono)
        for i in mono.indices where !mono[i].isFinite { mono[i] = 0 }
        progress(1)
        return cancel.isCancelled ? nil : AnalysisSignal(sampleRate: outRate, samples: mono)
    }
}

/// The analysis sound of the project's media, read once and kept in memory while the project is open (about 2.6 MB a
/// minute, up to `CacheBudget.analysisAudio`: 48–192 MB; the least recently used go when memory is short). Beat grids, the result worth keeping, are saved on
/// the media items themselves (`MediaItem.beats`).
final class AnalysisAudioCache {
    private let library: MediaLibrary
    private let cache = NSCache<NSString, Box>()

    private final class Box {
        let signal: AnalysisSignal
        weak var source: AVURLAsset?
        let trackID: CMPersistentTrackID
        init(_ signal: AnalysisSignal, source: AVURLAsset, trackID: CMPersistentTrackID) {
            self.signal = signal
            self.source = source
            self.trackID = trackID
        }
    }

    init(library: MediaLibrary) {
        self.library = library
        cache.totalCostLimit = CacheBudget.device.analysisAudio
    }

    /// Forgets every file's sound (a memory warning); read again when next needed.
    func removeAll() { cache.removeAllObjects() }

    /// The media file's sound at the analysis rate, read in the background if it isn't kept already. nil: no sound,
    /// unreadable, not open yet, or cancelled (the flag, or the calling task).
    /// `stream`: which of the file's sound tracks (AudioStreams.swift); the first by default.
    func signal(for item: MediaItem, stream: Int = 0, mix: AnalysisMix = .average, cancel: AnalysisCancelFlag,
                progress: @escaping @Sendable (Double) -> Void) async -> AnalysisSignal? {
        guard !Task.isCancelled, !cancel.isCancelled, item.hasAudio, item.hasFile,
              let entry = library.entry(item.id), entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
              let track = entry.audio(stream: max(0, stream)) else { return nil }
        let key = AnalysisAudioCache.key(item.id, stream: stream, mix: mix)
        let asset = entry.asset, length = entry.length, id = track.trackID
        // Relink and Undo preserve media UUIDs. A late read of the previous source
        // must neither supply the next edit nor poison its cache.
        func current() -> Bool {
            guard !Task.isCancelled, !cancel.isCancelled, let now = library.entry(item.id) else { return false }
            return now.asset === asset && now.audio(stream: max(0, stream))?.trackID == id
        }
        // A replacement in Files can keep the URL and the open asset.
        // Check before handing a cached song to the beat or remix planner.
        func usable() async -> Bool {
            if mix == .music {
                guard let revision = entry.fileIdentity, await MediaFileIdentity.read(asset.url) == revision else { return false }
            }
            return current()
        }
        if let kept = cache.object(forKey: key), kept.source === asset, kept.trackID == id {
            guard await usable() else { return nil }
            progress(1)
            return current() ? kept.signal : nil
        }
        let read = await withTaskCancellationHandler {
            await MediaReadWorker().signal(asset, id: id, length: length, mix: mix, cancel: cancel, progress: progress)
        } onCancel: {
            cancel.cancel()
        }
        guard let read, await usable() else { return nil }
        cache.setObject(Box(read, source: asset, trackID: id), forKey: key,
                        cost: read.samples.capacity * MemoryLayout<Float>.size)
        return read
    }

    /// Forgets a file's sound (it changed, or was replaced).
    func forget(_ mediaID: UUID) {
        for stream in 0..<64 {
            for mix in AnalysisMix.allCases {
                cache.removeObject(forKey: AnalysisAudioCache.key(mediaID, stream: stream, mix: mix))
            }
        }
    }

    private static func key(_ id: UUID, stream: Int, mix: AnalysisMix) -> NSString {
        "\(id.uuidString)/\(max(0, stream))/\(mix.rawValue)" as NSString
    }
}

struct AnalysisSampleAlignment {
    let gap: Int
    let accepted: Range<Int>
    var skip: Int { accepted.lowerBound }

    init?(pts: Double, rate: Double, length: Double, written: Int, frames: Int) {
        guard pts.isFinite, abs(pts) <= length + 1, rate.isFinite, rate > 0,
              let limit = Int(exactly: (length * rate).rounded(.down)), limit >= 0,
              written >= 0, frames >= 0, let start = Int(exactly: (pts * rate).rounded()) else { return nil }
        // Resampling may put consecutive timestamps a sample apart.
        let (offset, overflow) = start.subtractingReportingOverflow(written)
        guard !overflow, offset > Int.min else { return nil }
        // Movie import trims a short trailing audio overrun to the final picture.
        // Planning a remix against that tail would lose it again on placement.
        let remaining = max(0, limit - written)
        gap = offset > 1 ? min(remaining, offset) : 0
        let first = offset < -1 ? min(frames, -offset) : 0
        accepted = first..<(first + min(frames - first, remaining - gap))
    }
}
