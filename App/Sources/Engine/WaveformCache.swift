import AVFoundation
import EditorCore

/// The shapes of the project's sounds, for drawing them on the timeline. Reading a whole sound takes a moment, so
/// each is made once, in the background, and kept in the project's folder.
final class WaveformCache {
    private let library: MediaLibrary
    private let folder: URL
    private let queue = DispatchQueue(label: "editor.waveforms", qos: .utility)
    private let lock = NSLock()
    /// A subset mixed for analysis must never stand in for the full recording.
    private struct Key: Hashable {
        let id: UUID
        let stream: Int
        var mix: [Int] = []
    }
    private var ready: [Key: Waveform] = [:]
    /// Streams without sound, or whose sound can't be read: not tried again.
    private var missing: Set<Key> = []
    private var waiting: [Key: [(Waveform?) -> Void]] = [:]

    /// `folder`: where the made waveforms are kept (one small file per media file).
    init(library: MediaLibrary, folder: URL) {
        self.library = library
        self.folder = folder
    }

    /// The shape of a media file's sound. Returns it at once when it is already in memory; otherwise nil, and
    /// `completion` is called later on the main queue (nil: no sound, or it can't be read). `completion` is not
    /// called when the waveform is returned at once.
    /// `stream`: which of the file's sound tracks (AudioStreams.swift); the first by default.
    @discardableResult
    func waveform(for item: MediaItem, stream: Int = 0, completion: @escaping (Waveform?) -> Void) -> Waveform? {
        let key = Key(id: item.id, stream: max(0, stream))
        lock.lock()
        if let waveform = ready[key] {
            lock.unlock()
            return waveform
        }
        if !item.hasAudio || !item.hasFile || missing.contains(key) {
            lock.unlock()
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            lock.unlock()
            return nil
        }
        waiting[key] = [completion]
        lock.unlock()

        // The first stream keeps the name it always had, so waveforms made before streams are found again.
        let name = key.stream == 0 ? item.id.uuidString : item.id.uuidString + "-s\(key.stream + 1)"
        let file = folder.appendingPathComponent(name + ".waveform")
        let entry = library.entry(item.id)
        queue.async { [weak self] in
            if let data = try? Data(contentsOf: file), let saved = Waveform(encoded: data) {
                self?.finish(key, saved, final: true)
                return
            }
            // Not open yet (the project is still loading): say so now, and let a later ask try again.
            guard let entry else { self?.finish(key, nil, final: false); return }
            guard let track = entry.audio(stream: key.stream), let made = WaveformCache.read(entry.asset, track: track) else {
                self?.finish(key, nil, final: true)
                return
            }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? made.encoded().write(to: file, options: .atomic)
            self?.finish(key, made, final: true)
        }
        return nil
    }

    /// The shape of what a clip plays: its stream of the file, or every stream drawn as one for a clip that plays
    /// them all (`Clip.allAudioStreams`). As `waveform(for:stream:completion:)`: returned at once when ready,
    /// else given to `completion` later on the main queue.
    @discardableResult
    func waveform(for clip: Clip, of item: MediaItem, completion: @escaping (Waveform?) -> Void) -> Waveform? {
        let streams = clip.audioStreams(of: max(1, item.audioStreamCount))
        guard streams.count > 1 else { return waveform(for: item, stream: streams.first ?? 0, completion: completion) }
        return waveform(for: item, streams: streams, completion: completion)
    }

    /// Several streams of a file drawn as one (`Waveform.combined`), kept once made.
    @discardableResult
    func waveform(for item: MediaItem, streams: [Int], completion: @escaping (Waveform?) -> Void) -> Waveform? {
        var seen = Set<Int>()
        // Order matters for mismatched sample rates (the first stream defines the rate).
        let streams = streams.filter { $0 >= 0 && seen.insert($0).inserted }
        guard let first = streams.first else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        if streams.count == 1 { return waveform(for: item, stream: first, completion: completion) }
        let key = Key(id: item.id, stream: Clip.allAudioStreams, mix: streams)
        lock.lock()
        if let made = ready[key] {
            lock.unlock()
            return made
        }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            lock.unlock()
            return nil
        }
        waiting[key] = [completion]
        lock.unlock()

        // Even when every input is cached, combining hours of peaks can stall the timeline.
        let group = DispatchGroup()
        let inputLock = NSLock()
        var found: [Int: Waveform] = [:]
        for stream in streams {
            group.enter()
            let collect: (Waveform?) -> Void = { wave in
                inputLock.withLock { found[stream] = wave }
                group.leave()
            }
            if let wave = waveform(for: item, stream: stream, completion: collect) { collect(wave) }
        }
        group.notify(queue: queue) { [weak self] in
            let inputs = inputLock.withLock { streams.compactMap { found[$0] } }
            self?.finish(key, Waveform.combined(inputs), final: false)
        }
        return nil
    }

    private func finish(_ key: Key, _ waveform: Waveform?, final: Bool) {
        lock.lock()
        if let waveform { ready[key] = waveform } else if final { missing.insert(key) }
        let callbacks = waiting.removeValue(forKey: key) ?? []
        lock.unlock()
        DispatchQueue.main.async { callbacks.forEach { $0(waveform) } }
    }

    /// Decodes the whole sound once and keeps only its peaks.
    private static func read(_ asset: AVAsset, track: AVAssetTrack) -> Waveform? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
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

        var builder: WaveformBuilder?
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            // A hot device: wait (PerformanceMonitor.swift). Nothing cancels a waveform.
            BackgroundWork.shared.waitWhilePaused { false }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            if builder == nil {
                // The sample rate and channel count come from what the reader actually hands out.
                guard let format = CMSampleBufferGetFormatDescription(buffer),
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      basic.mSampleRate > 0, basic.mChannelsPerFrame > 0 else { return nil }
                builder = WaveformBuilder(sampleRate: basic.mSampleRate, channels: Int(basic.mChannelsPerFrame))
            }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if samples.count < count { samples = [Float](repeating: 0, count: count) }
            let status: OSStatus = samples.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                                  destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            samples.withUnsafeBufferPointer { all in
                builder?.append(UnsafeBufferPointer(rebasing: all[0..<count]))
            }
        }
        guard reader.status == .completed, let builder else { return nil }
        return builder.finish()
    }
}
