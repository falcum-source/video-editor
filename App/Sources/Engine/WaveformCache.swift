import AVFoundation
import Combine
import CryptoKit
import EditorCore

/// The shapes of the project's sounds, for drawing them on the timeline. Reading a whole sound takes a moment, so
/// each is made once, in the background, and kept in the project's folder.
final class WaveformCache {
    private let library: MediaLibrary
    private let folder: URL
    private let reopened = PassthroughSubject<MediaItem, Never>()
    private let queue = DispatchQueue(label: "editor.waveforms", qos: .utility)
    private let lock = NSLock()
    /// A subset mixed for analysis must never stand in for the full recording.
    private struct Key: Hashable {
        let id: UUID
        let url: URL
        let revision: MediaFileIdentity?
        let fallback: UUID?
        let trackIDs: [CMPersistentTrackID]
        let stream: Int
        let mix: [Int]

        init(id: UUID, source: MediaLibrary.Loaded, stream: Int, mix: [Int] = []) {
            self.id = id
            url = source.asset.url
            revision = source.fileIdentity
            fallback = revision == nil ? source.loadID : nil
            trackIDs = source.streams.map(\.trackID)
            self.stream = stream
            self.mix = mix
        }

        func matches(_ entry: MediaLibrary.Loaded?) -> Bool {
            guard let entry else { return false }
            return self == Key(id: id, source: entry, stream: stream, mix: mix)
        }

        // A file replaced in Files may have the same URL, and reordered
        // microphone tracks can have the same stream indexes after a reload.
        var diskName: String? {
            guard let revision else { return nil }
            let token = "\(url.lastPathComponent)/\(revision.renderToken)/\(trackIDs)"
            let digest = SHA256.hash(data: Data(token.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            return "\(id)-\(digest)-s\(stream).waveform"
        }
    }
    // Eight 2-hour streams at 48 kHz need about 53 MiB including array slack.
    private var ready = WaveformMemory<Key>(limit: max(64 << 20, CacheBudget.device.analysisAudio))
    private final class Visible {
        let viewers = WaveformViewers()
        lazy var updates = PassthroughSubject<Waveform?, Never>()

        func watch(_ receive: @escaping (Waveform?) -> Void) -> AnyCancellable {
            let ticket = updates.sink(receiveValue: receive)
            return AnyCancellable { [viewers] in
                ticket.cancel()
                viewers.detach()
            }
        }
    }
    @MainActor private var visible: [Key: Visible] = [:]
    /// Streams without sound, or whose sound can't be read: not tried again.
    private var missing: Set<Key> = []
    private typealias Reads = WaveformReads<Key>
    private var reads = Reads()

    /// `folder`: where the made waveforms are kept (one small file per media file).
    init(library: MediaLibrary, folder: URL) {
        self.library = library
        self.folder = folder
    }

    /// Drop only the in-memory peaks. Visible slices keep their own columns and
    /// in-flight readers still deliver once to the remaining subscribers.
    func trim() { lock.withLock { ready.removeAll() } }

    /// The shape of a media file's sound. Returns it at once when it is already in memory; otherwise nil, and
    /// `completion` is called later on the main queue (nil: no sound, or it can't be read). `completion` is not
    /// called when the waveform is returned at once.
    /// `stream`: which of the file's sound tracks (AudioStreams.swift); the first by default.
    @discardableResult
    func waveform(for item: MediaItem, stream: Int = 0, completion: @escaping (Waveform?) -> Void) -> Waveform? {
        guard stream >= 0, let source = library.waveformSource(item) else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        return waveform(for: item, source: source, stream: stream, completion: completion)
    }

    // Pin the same recording for every stream of a mix. A concurrent
    // replacement must not contribute one channel to an older request.
    private func waveform(for item: MediaItem, source: MediaLibrary.Loaded, stream: Int,
                          client: Reads.Client = .analysis,
                          completion: @escaping (Waveform?) -> Void) -> Waveform? {
        let key = Key(id: item.id, source: source, stream: stream)
        lock.lock()
        if let waveform = ready.get(key) {
            lock.unlock()
            return waveform
        }
        if (!item.hasAudio && item.kind != .audio) || !item.hasFile || missing.contains(key) {
            lock.unlock()
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        let requested = reads.start(key, for: client, completion: completion)
        lock.unlock()
        guard let job = requested else { return nil }

        let folder = self.folder
        queue.async {
            func cancelled() -> Bool { self.lock.withLock { job.stopIfUnused() } }
            guard !cancelled(), let entry = self.library.entry(item.id), key.matches(entry) else {
                self.finish(key, job, nil, final: false)
                return
            }
            if let revision = key.revision, MediaFileIdentity.readOnWorker(key.url) != revision {
                self.finish(key, job, nil, final: false)
                return
            }
            let file = key.diskName.map { folder.appendingPathComponent($0) }
            if let file, let data = try? Data(contentsOf: file), let saved = Waveform(encoded: data) {
                self.finish(key, job, saved, final: true)
                return
            }
            guard let track = entry.audio(stream: key.stream) else {
                self.finish(key, job, nil, final: false)
                return
            }
            guard let made = WaveformCache.read(entry.asset, track: track, length: entry.length, cancelled: cancelled) else {
                self.finish(key, job, nil, final: true)
                return
            }
            if let file {
                guard MediaFileIdentity.readOnWorker(key.url) == key.revision else {
                    self.finish(key, job, nil, final: false)
                    return
                }
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? made.encoded().write(to: file, options: .atomic)
            }
            self.finish(key, job, made, final: true)
        }
        return nil
    }

    /// The shape of what a clip plays: its stream of the file, or every stream drawn as one for a clip that plays
    /// them all (`Clip.allAudioStreams`). As `waveform(for:stream:completion:)`: returned at once when ready,
    /// else given to `completion` later on the main queue.
    @discardableResult
    func waveform(for clip: Clip, of item: MediaItem, completion: @escaping (Waveform?) -> Void) -> Waveform? {
        // The current entry can still be the replacement while Undo is
        // reopening a recording. Resolve the count and peaks from one load.
        guard let source = library.waveformSource(item) else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        return waveform(for: item, source: source, streams: clip.audioStreams(of: source.streams.count),
                        completion: completion)
    }

    private func matchingEntry(_ item: MediaItem) -> MediaLibrary.Loaded? {
        guard let entry = library.entry(item.id) else { return nil }
        let actual = entry.asset.url, expected = library.url(item)
        guard actual == expected || actual.standardizedFileURL == expected.standardizedFileURL else { return nil }
        return entry
    }

    /// An Undo outside the recent-source cache changes the project before the file reopens.
    /// The timeline won't get another project edit when the file is ready.
    @MainActor
    func sourceReopened(_ item: MediaItem) { reopened.send(item) }

    /// A restored recording can have the same project fields but new
    /// pictures and sound. Mounted, already-delivered slices need this too.
    @MainActor
    func observeReopenedMedia(_ receive: @escaping (MediaItem) -> Void) -> AnyCancellable {
        reopened.sink(receiveValue: receive)
    }

    /// A recycled view cancels its wait. Match both keys because relinking preserves the media ID.
    @MainActor
    func timelineWaveform(for clip: Clip, of item: MediaItem,
                          receive: @escaping (Waveform?) -> Void) -> AnyCancellable? {
        guard item.hasFile, !item.fileName.isEmpty else { return nil }
        if let entry = matchingEntry(item) {
            return listen(item, source: entry, streams: clip.audioStreams(of: entry.streams.count), receive: receive)
        }
        var listening: AnyCancellable?
        let opening = reopened
            .filter { $0.id == item.id && $0.fileName == item.fileName }
            .first()
            .sink { [weak self] _ in
                guard let self, let entry = self.matchingEntry(item) else { return }
                listening = self.listen(item, source: entry, streams: clip.audioStreams(of: entry.streams.count), receive: receive)
            }
        return AnyCancellable { opening.cancel(); listening?.cancel() }
    }

    /// Hundreds of mounted slices may come and go before one long recording
    /// finishes decoding. Give the decoder one completion per stream or mix,
    /// and keep the read only while a view or analysis still needs it.
    @MainActor
    private func listen(_ item: MediaItem, source: MediaLibrary.Loaded, streams: [Int],
                        receive: @escaping (Waveform?) -> Void) -> AnyCancellable? {
        guard let first = streams.first else { receive(nil); return nil }
        let key = Key(id: item.id, source: source, stream: first, mix: streams)
        if let pending = visible[key], pending.viewers.join() { return pending.watch(receive) }
        let pending = Visible()
        if let ready = waveform(for: item, source: source, streams: streams,
                                client: .timeline(pending.viewers), completion: { [weak self, weak pending] wave in
            guard let self, let pending, self.visible[key] === pending else { return }
            self.visible[key] = nil
            pending.updates.send(key.matches(self.library.entry(item.id)) ? wave : nil)
            pending.updates.send(completion: .finished)
        }) {
            visible[key] = nil
            receive(ready)
            return nil
        }
        // The cache always delivers a miss asynchronously on the main queue.
        visible[key] = pending
        return pending.watch(receive)
    }

    /// Several streams of a file drawn as one (`Waveform.combined`), kept once made.
    @discardableResult
    func waveform(for item: MediaItem, streams: [Int], completion: @escaping (Waveform?) -> Void) -> Waveform? {
        var seen = Set<Int>()
        let streams = streams.filter { seen.insert($0).inserted }.sorted()
        guard let source = library.waveformSource(item) else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        return waveform(for: item, source: source, streams: streams, completion: completion)
    }

    private func waveform(for item: MediaItem, source: MediaLibrary.Loaded, streams: [Int],
                          client: Reads.Client = .analysis,
                          completion: @escaping (Waveform?) -> Void) -> Waveform? {
        guard let first = streams.first, first >= 0 else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        if streams.count == 1 {
            return waveform(for: item, source: source, stream: first, client: client, completion: completion)
        }
        let key = Key(id: item.id, source: source, stream: Clip.allAudioStreams, mix: streams)
        lock.lock()
        if let made = ready.get(key) {
            lock.unlock()
            return made
        }
        let requested = reads.start(key, for: client, completion: completion)
        lock.unlock()
        guard let job = requested else { return nil }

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
            if let wave = waveform(for: item, source: source, stream: stream, client: .mix(job),
                                   completion: collect) { collect(wave) }
        }
        group.notify(queue: queue) {
            func cancelled() -> Bool { self.lock.withLock { job.stopIfUnused() } }
            guard !cancelled() else {
                self.finish(key, job, nil, final: false)
                return
            }
            let inputs = inputLock.withLock { streams.compactMap { found[$0] } }
            // Never cache a partial result. A temporarily missing voice track could otherwise be
            // mistaken for silence in analysis, even after its source opens.
            let complete = inputs.count == streams.count && key.matches(self.library.entry(key.id))
            let combined = complete ? Self.outline(inputs, cancelled: cancelled) : nil
            self.finish(key, job, combined, final: false)
        }
        return nil
    }

    private func finish(_ key: Key, _ job: Reads.Job, _ waveform: Waveform?, final: Bool) {
        lock.lock()
        let result = reads.finish(key, job: job)
        if result.current {
            if let waveform { ready.keep(waveform, for: key) } else if final { missing.insert(key) }
        }
        lock.unlock()
        DispatchQueue.main.async {
            let current = result.current && key.matches(self.library.entry(key.id))
            result.callbacks.forEach { $0(current ? waveform : nil) }
        }
    }

    /// Core combines like-rate peak pyramids directly. A recorder may use 44.1 kHz for music
    /// and 48 kHz for the mic. Draw both on a common 5 ms grid without resampling the audio.
    static func outline(_ waves: [Waveform], cancelled: () -> Bool = { false }) -> Waveform? {
        guard let first = waves.first, waves.allSatisfy({ !$0.isEmpty && $0.sampleRate > 0 }) else { return nil }
        if waves.allSatisfy({ $0.sampleRate == first.sampleRate }) { return Waveform.combined(waves) }
        let duration = waves.map(\.duration).max() ?? .zero
        var builder = WaveformBuilder(sampleRate: 200, channels: 2, samplesPerPeak: 1)
        let count = Int(ceil(duration.seconds * 200))
        for start in stride(from: 0, to: count, by: 4096) {
            guard !cancelled() else { return nil }
            let length = min(count - start, 4096)
            let range = TimeRange(start: Time(seconds: Double(start) / 200), duration: Time(seconds: Double(length) / 200))
            var extremes = [Float](repeating: 0, count: length * 2)
            for wave in waves {
                let samples = wave.peaks(in: range, count: length)
                for i in 0..<length {
                    extremes[2 * i] = min(extremes[2 * i], samples.low[i])
                    extremes[2 * i + 1] = max(extremes[2 * i + 1], samples.high[i])
                }
            }
            builder.append(extremes)
        }
        return builder.finish()
    }

    /// Decodes the whole sound once and keeps only its peaks.
    private static func read(_ asset: AVAsset, track: AVAssetTrack, length: Time,
                             cancelled: () -> Bool) -> Waveform? {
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
        var written = 0
        while let buffer = output.copyNextSampleBuffer() {
            BackgroundWork.shared.waitWhilePaused(cancelled: cancelled)
            if cancelled() { reader.cancelReading(); return nil }
            guard CMSampleBufferGetNumSamples(buffer) > 0 else { continue }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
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
            guard status == kCMBlockBufferNoErr, let channels = builder?.channels,
                  let rate = builder?.sampleRate, count % channels == 0 else { return nil }
            // A microphone can start later than the picture or have a gap between takes.
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            guard pts.isFinite, abs(pts) <= length.seconds + 1, rate <= 1_000_000 else { return nil }
            let start = Int((pts * rate).rounded())
            if start > written {
                let zeros = [Float](repeating: 0, count: channels * 4096)
                while written < start {
                    if cancelled() { reader.cancelReading(); return nil }
                    let gap = min(start - written, 4096)
                    zeros.withUnsafeBufferPointer { builder?.append(UnsafeBufferPointer(rebasing: $0[..<(gap * channels)])) }
                    written += gap
                }
            }
            let skip = min(count / channels, max(0, written - start))
            samples.withUnsafeBufferPointer { all in
                builder?.append(UnsafeBufferPointer(rebasing: all[(skip * channels)..<count]))
            }
            written += count / channels - skip
        }
        guard reader.status == .completed, let builder else { return nil }
        return builder.finish()
    }
}
