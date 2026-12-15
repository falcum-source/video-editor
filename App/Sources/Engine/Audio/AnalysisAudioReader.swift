import AVFoundation
import EditorCore

/// A flag a background read checks between buffers; set from any thread.
final class AnalysisCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Reads a media file's sound for analysis (beats, sync by sound): its first sound track, resampled by the reader
/// to `AnalysisSignal.standardRate`, the channels averaged into one. Runs on the calling thread: call it off the
/// main thread.
enum AnalysisAudioReader {
    /// nil when the file has no sound, can't be read, or the read was cancelled. `progress` gets 0…1 as it reads.
    /// `length`: how long the file plays, for the progress.
    static func read(_ asset: AVAsset, track: AVAssetTrack, length: Time, rate: Double = AnalysisSignal.standardRate,
                     range: TimeRange? = nil,
                     cancel: AnalysisCancelFlag, progress: (Double) -> Void) -> AnalysisSignal? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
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
        mono.reserveCapacity(Int(total * rate) + 1024)
        var channels = 0
        var outRate = rate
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
            if channels == 0 {
                guard let format = CMSampleBufferGetFormatDescription(buffer),
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      basic.mSampleRate > 0, basic.mChannelsPerFrame > 0 else { return nil }
                channels = Int(basic.mChannelsPerFrame)
                outRate = basic.mSampleRate
            }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let status: OSStatus = scratch.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                                  destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            let frames = count / channels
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
            let done = Double(mono.count) / outRate / total
            if done - lastReport >= 0.01 { lastReport = done; progress(min(1, done)) }
        }
        guard reader.status == .completed, channels > 0 else { return nil }
        for i in mono.indices where !mono[i].isFinite { mono[i] = 0 }
        progress(1)
        return AnalysisSignal(sampleRate: outRate, samples: mono)
    }
}

/// The analysis sound of the project's media, read once and kept in memory while the project is open (about 2.6 MB a
/// minute, up to `CacheBudget.analysisAudio`: 48–192 MB; the least recently used go when memory is short). Beat grids, the result worth keeping, are saved on
/// the media items themselves (`MediaItem.beats`).
final class AnalysisAudioCache {
    private let library: MediaLibrary
    private let queue = DispatchQueue(label: "editor.analysis-audio", qos: .utility, attributes: .concurrent)
    private let cache = NSCache<NSString, Box>()

    private final class Box {
        let signal: AnalysisSignal
        init(_ signal: AnalysisSignal) { self.signal = signal }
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
    func signal(for item: MediaItem, stream: Int = 0, cancel: AnalysisCancelFlag,
                progress: @escaping (Double) -> Void) async -> AnalysisSignal? {
        let key = AnalysisAudioCache.key(item.id, stream: stream)
        if let kept = cache.object(forKey: key) {
            progress(1)
            return kept.signal
        }
        guard item.hasAudio, item.hasFile, let entry = library.entry(item.id),
              let track = entry.audio(stream: max(0, stream)) else { return nil }
        let asset = entry.asset, length = entry.length
        let read: AnalysisSignal? = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<AnalysisSignal?, Never>) in
                queue.async {
                    done.resume(returning: AnalysisAudioReader.read(asset, track: track, length: length, cancel: cancel,
                                                                      progress: progress))
                }
            }
        } onCancel: {
            cancel.cancel()
        }
        if let read {
            cache.setObject(Box(read), forKey: key, cost: read.samples.count * MemoryLayout<Float>.size)
        }
        return read
    }

    /// Forgets a file's sound (it changed, or was replaced).
    func forget(_ mediaID: UUID) {
        for stream in 0..<64 { cache.removeObject(forKey: AnalysisAudioCache.key(mediaID, stream: stream)) }
    }

    private static func key(_ id: UUID, stream: Int) -> NSString { "\(id.uuidString)/\(max(0, stream))" as NSString }
}
