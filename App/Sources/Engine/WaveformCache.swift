import AVFoundation
import EditorCore

/// The shapes of the project's sounds, for drawing them on the timeline. Reading a whole sound takes a moment, so
/// each is made once, in the background, and kept in the project's folder.
final class WaveformCache {
    private let library: MediaLibrary
    private let folder: URL
    private let queue = DispatchQueue(label: "editor.waveforms", qos: .utility)
    private let lock = NSLock()
    private var ready: [UUID: Waveform] = [:]
    /// Files without sound, or whose sound can't be read: not tried again.
    private var missing: Set<UUID> = []
    private var waiting: [UUID: [(Waveform?) -> Void]] = [:]

    /// `folder`: where the made waveforms are kept (one small file per media file).
    init(library: MediaLibrary, folder: URL) {
        self.library = library
        self.folder = folder
    }

    /// The shape of a media file's sound. Returns it at once when it is already in memory; otherwise nil, and
    /// `completion` is called later on the main queue (nil: no sound, or it can't be read). `completion` is not
    /// called when the waveform is returned at once.
    @discardableResult
    func waveform(for item: MediaItem, completion: @escaping (Waveform?) -> Void) -> Waveform? {
        lock.lock()
        if let waveform = ready[item.id] {
            lock.unlock()
            return waveform
        }
        if !item.hasAudio || !item.hasFile || missing.contains(item.id) {
            lock.unlock()
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        if waiting[item.id] != nil {
            waiting[item.id]?.append(completion)
            lock.unlock()
            return nil
        }
        waiting[item.id] = [completion]
        lock.unlock()

        let id = item.id
        let file = folder.appendingPathComponent(id.uuidString + ".waveform")
        let entry = library.entry(id)
        queue.async { [weak self] in
            if let data = try? Data(contentsOf: file), let saved = Waveform(encoded: data) {
                self?.finish(id, saved, final: true)
                return
            }
            // Not open yet (the project is still loading): say so now, and let a later ask try again.
            guard let entry else { self?.finish(id, nil, final: false); return }
            guard let track = entry.audio, let made = WaveformCache.read(entry.asset, track: track) else {
                self?.finish(id, nil, final: true)
                return
            }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? made.encoded().write(to: file, options: .atomic)
            self?.finish(id, made, final: true)
        }
        return nil
    }

    private func finish(_ id: UUID, _ waveform: Waveform?, final: Bool) {
        lock.lock()
        if let waveform { ready[id] = waveform } else if final { missing.insert(id) }
        let callbacks = waiting.removeValue(forKey: id) ?? []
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
