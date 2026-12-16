import AVFoundation
import Combine
import EditorCore
import Foundation

// Reversed copies of media files, for reversed clips (`Clip.reversed`). AVFoundation only plays forwards, and
// decoding a compressed video backwards frame by frame is far too slow to play, so a reversed clip plays from a copy
// of its file made backwards once, in the background: the picture as a video file and the sound as a plain-sample
// file. Time t in a copy is the original's `length - t`, the length being the media item's (`MediaItem.duration`).
// The copies live in the project's folder (Cache/Reversed) and are kept for next time.

/// The opened reversed copies of a project's files (for the timeline builder). Safe from any thread.
final class ReversedMedia {
    struct Copy {
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        /// Kept open: a track doesn't keep its file's asset alive.
        let assets: [AVURLAsset]
        /// The reversed sound of every stream of a file with several (`audio` is the first's), by stream index.
        var audioStreams: [AVAssetTrack?] = []
        /// IDs on the original recording. A CAF gets its own unrelated track ID.
        var sourceTrackIDs: [Int] = []
        var hold = PictureHold()

        /// The reversed sound of a stream (AudioStreams.swift); nil when not made.
        func audio(stream: Int) -> AVAssetTrack? {
            if stream == 0 { return audio }
            return audioStreams.indices.contains(stream) ? audioStreams[stream] : nil
        }
    }

    private var copies: [UUID: Copy] = [:]
    private let lock = NSLock()

    func entry(_ mediaID: UUID) -> Copy? { lock.withLock { copies[mediaID] } }

    func set(_ copy: Copy, for mediaID: UUID) { lock.withLock { copies[mediaID] = copy } }

    func forget(_ mediaID: UUID) { lock.withLock { copies[mediaID] = nil } }

    /// The project folder's place for the copies of a media file (by its file name, so a relinked file gets copies
    /// of its own).
    static func urls(for item: MediaItem, mediaFolder: URL) -> (video: URL, audio: URL) {
        let folder = mediaFolder.deletingLastPathComponent()
            .appendingPathComponent("Cache", isDirectory: true).appendingPathComponent("Reversed", isDirectory: true)
        let base = (item.fileName as NSString).deletingPathExtension
        return (folder.appendingPathComponent(base + "-reversed.mov"), folder.appendingPathComponent(base + "-reversed.caf"))
    }

    /// Never read the old index-only CAFs. A file replaced at the same path
    /// can have a different microphone at the same stream index.
    static func audioURL(_ audio: URL, stream: Int, sourceTrackID: Int) -> URL {
        let base = audio.deletingPathExtension().lastPathComponent
        let name = "\(base)-s\(stream + 1)-track\(sourceTrackID).caf"
        return audio.deletingLastPathComponent().appendingPathComponent(name)
    }
}

/// How far making reversed copies has got, for a progress bar (`model.reverseProgress`). Used from the main thread.
final class ReverseProgress: ObservableObject {
    /// 0…1 over the copies being made now.
    @Published private(set) var fraction: Double = 0
    /// Copies are being made.
    @Published private(set) var isRunning = false
    /// The media items whose copies are being made.
    @Published private(set) var mediaIDs: Set<UUID> = []

    private var parts: [UUID: Double] = [:]
    var jobs: [UUID: Task<Void, Never>] = [:]

    func begin(_ id: UUID) {
        parts[id] = 0
        mediaIDs.insert(id)
        update()
    }

    func report(_ id: UUID, _ value: Double) {
        guard parts[id] != nil else { return }
        parts[id] = min(max(value, 0), 1)
        update()
    }

    func end(_ id: UUID) {
        parts[id] = nil
        jobs[id] = nil
        mediaIDs.remove(id)
        update()
    }

    private func update() {
        isRunning = !parts.isEmpty
        fraction = parts.isEmpty ? 0 : parts.values.reduce(0, +) / Double(parts.count)
    }
}

/// Makes the reversed copies of one file.
enum ReverseProxyMaker {
    enum Failure: Error { case cannotRead, cannotWrite }

    /// Most memory spent on decoded frames held at once (they are written out backwards a stretch at a time).
    static let frameBudget = 192 * 1024 * 1024

    /// The reversed picture of a video track: decoded a stretch at a time from the end, each stretch's frames
    /// written last first. `progress` 0…1.
    static func reverseVideo(_ asset: AVURLAsset, track: AVAssetTrack, length: Time, to url: URL,
                             progress: @escaping (Double) -> Void) async throws {
        let (size, transform, fps, range) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .timeRange)
        let width = Int(abs(size.width).rounded()), height = Int(abs(size.height).rounded())
        guard width > 0, height > 0 else { throw Failure.cannotRead }
        let rate = Double(fps > 0 ? fps : 30)
        let first = max(.zero, Time(range.start))
        let last = min(Time(range.end), length)
        guard last > first else { throw Failure.cannotRead }
        // Seconds per stretch, so its decoded frames stay within the budget.
        let perFrame = Double(width * height) * 1.5
        let window = Time(seconds: min(2, max(0.2, Double(frameBudget) / perFrame / rate)))

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let bits = Double(width * height) * rate * 0.3
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bits,
                                              AVVideoMaxKeyFrameIntervalKey: Int(rate.rounded())] as [String: Any],
        ]
        if !writer.canApply(outputSettings: settings, forMediaType: .video) { settings[AVVideoCodecKey] = AVVideoCodecType.h264 }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw Failure.cannotWrite }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.cannotWrite }
        writer.startSession(atSourceTime: .zero)

        // The start of the frame after the stretch being done (already written): the end of the stretch's last frame.
        var after = last
        var end = last
        while end > first {
            try Task.checkCancellation()
            let start = max(first, end - window)
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: start.cm, end: end.cm)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw Failure.cannotRead }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? Failure.cannotRead }
            var frames: [(time: Time, buffer: CVPixelBuffer)] = []
            while let sample = output.copyNextSampleBuffer() {
                let t = Time(CMSampleBufferGetPresentationTimeStamp(sample))
                // A reader can hand over a frame from just before its range: each frame belongs to one stretch.
                guard t >= start, t < end, let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                frames.append((t, buffer))
            }
            guard reader.status != .failed else { throw reader.error ?? Failure.cannotRead }
            frames.sort { $0.time < $1.time }
            for frame in frames.reversed() {
                let duration = after - frame.time
                after = frame.time
                guard duration > .zero else { continue }
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                // Shown from the original's (length − end of the frame) on.
                guard adaptor.append(frame.buffer, withPresentationTime: (length - frame.time - duration).cm) else {
                    throw writer.error ?? Failure.cannotWrite
                }
            }
            end = start
            progress(Double((last - end).flicks) / Double((last - first).flicks))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: (length - first).cm)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.cannotWrite }
    }

    /// The reversed sound of a track, as 32-bit float samples: decoded forwards into a scratch file, then read back
    /// from its end. The copy is exactly `length` long (silence where the original's sound is shorter).
    static func reverseAudio(_ asset: AVURLAsset, track: AVAssetTrack, length: Time, to url: URL,
                             progress: @escaping (Double) -> Void) async throws {
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              basic.mSampleRate > 0 else { throw Failure.cannotRead }
        let sampleRate = basic.mSampleRate
        let channels = Int(max(1, min(basic.mChannelsPerFrame, 8)))
        let total = Int64((length.seconds * sampleRate).rounded(.down))
        guard total > 0 else { throw Failure.cannotRead }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels,
        ])
        guard reader.canAdd(output) else { throw Failure.cannotRead }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.cannotRead }

        // Forwards into a scratch file of interleaved floats, the first sample at time zero.
        let scratch = url.deletingPathExtension().appendingPathExtension("forward")
        try? FileManager.default.removeItem(at: scratch)
        guard FileManager.default.createFile(atPath: scratch.path, contents: nil) else { throw Failure.cannotWrite }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let out = try FileHandle(forWritingTo: scratch)
        let frameBytes = channels * MemoryLayout<Float>.size
        var written: Int64 = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let at = Int64((CMSampleBufferGetPresentationTimeStamp(sample).seconds * sampleRate).rounded())
            if at > written {
                // A gap (or a late first sample): silence.
                let gap = min(at, total) - written
                if gap > 0 { try out.write(contentsOf: Data(count: Int(gap) * frameBytes)); written += gap }
            }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            let ok = data.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            guard ok == kCMBlockBufferNoErr else { continue }
            let skip = max(0, written - at)   // overlapping what is written already
            let frames = Int64(data.count / frameBytes) - skip
            let keep = min(frames, total - written)
            guard keep > 0 else { continue }
            try out.write(contentsOf: data.subdata(in: Int(skip) * frameBytes ..< Int(skip + keep) * frameBytes))
            written += keep
            progress(0.5 * Double(written) / Double(total))
        }
        guard reader.status != .failed else { throw reader.error ?? Failure.cannotRead }
        if written < total { try out.write(contentsOf: Data(count: Int(total - written) * frameBytes)); written = total }
        try out.close()

        // Backwards into the copy.
        try? FileManager.default.removeItem(at: url)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channels), interleaved: false) else { throw Failure.cannotWrite }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let input = try FileHandle(forReadingFrom: scratch)
        defer { try? input.close() }
        let chunk: Int64 = 65_536
        var end = total
        while end > 0 {
            try Task.checkCancellation()
            let start = max(0, end - chunk)
            let count = Int(end - start)
            try input.seek(toOffset: UInt64(start) * UInt64(frameBytes))
            guard let data = try input.read(upToCount: count * frameBytes), data.count == count * frameBytes,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let planes = buffer.floatChannelData else { throw Failure.cannotRead }
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Float.self)
                for i in 0..<count {
                    let from = (count - 1 - i) * channels
                    for c in 0..<channels { planes[c][i] = samples[from + c] }
                }
            }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            end = start
            progress(0.5 + 0.5 * Double(total - end) / Double(total))
        }
    }
}
