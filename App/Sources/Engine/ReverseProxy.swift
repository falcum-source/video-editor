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
        /// A regenerated reverse can have the same URL and track numbers.
        let loadID = UUID()
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        /// Kept open: a track doesn't keep its file's asset alive.
        let assets: [AVURLAsset]
        /// The reversed sound of every stream of a file with several (`audio` is the first's), by stream index.
        var audioStreams: [AVAssetTrack?] = []
        /// Files opened for these streams. A regenerated CAF can have the same path and track ID.
        var audioFiles: [Int: (url: URL, revision: MediaFileIdentity)] = [:]
        var hasMissingAudio: Bool { audioStreams.contains { $0 == nil } }
        /// IDs on the original recording. A CAF gets its own unrelated track ID.
        var sourceTrackIDs: [Int] = []
        var sourceRevision: MediaFileIdentity?
        var sourceLength: Time?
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

    /// Never read the old index-only CAFs. A file replaced at the same path
    /// can have a different microphone at the same stream index.
    static func audioURL(_ audio: URL, stream: Int, sourceTrackID: Int) -> URL {
        let base = audio.deletingPathExtension().lastPathComponent
        // Older copies could silently pad a failed decode with zeroes.
        let name = "\(base)-pcm2-s\(stream + 1)-track\(sourceTrackID).caf"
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

    private typealias Batch = ReverseVideoBatch<CVPixelBuffer>

    /// A file may change cadence at any point. The reader's actual buffer
    /// sizes bound each batch, independently of nominal frame rate.
    static func reverseVideo(_ asset: AVURLAsset, track: AVAssetTrack, length: Time, format: ReverseVideoFormat,
                             to url: URL, progress: @escaping (Double) -> Void) async throws {
        let (size, transform, fps, range) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .timeRange)
        let (scale, descriptions) = try await track.load(.naturalTimeScale, .formatDescriptions)
        guard let width = Int(exactly: abs(size.width).rounded()), let height = Int(exactly: abs(size.height).rounded()),
              (1...65536).contains(width), (1...65536).contains(height) else { throw Failure.cannotRead }
        let rate = Double(fps.isFinite && fps > 0 && fps < 1_000_000 ? fps : 30)
        let first = max(.zero, Time(range.start))
        let last = min(Time(range.end), length)
        guard last > first else { throw Failure.cannotRead }
        let nominal = Batch.window(width: width, height: height, fps: rate, tenBit: format.color.isHDR)
        var window = nominal
        try Task.checkCancellation()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings = [true, false].lazy.compactMap {
            format.settings(width: width, height: height, fps: rate, format: descriptions.first, hevc: $0)
        }.first { writer.canApply(outputSettings: $0, forMediaType: .video) }
        guard let settings else { throw Failure.cannotWrite }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        if scale > 0 { input.mediaTimeScale = scale }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw Failure.cannotWrite }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.cannotWrite }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        var after = last
        var end = last
        while end > first {
            try Task.checkCancellation()
            let start = max(first, end - window)
            var batch = try read(asset, track: track, start: start, end: end, pixelFormat: format.pixelFormat)
            let resume = batch.resume(before: start)
            guard resume < end else { throw Failure.cannotRead }
            while let frame = batch.pop(length: length, after: &after) {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? Failure.cannotWrite }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                guard adaptor.append(frame.picture, withPresentationTime: frame.presentation.cm) else {
                    throw writer.error ?? Failure.cannotWrite
                }
            }
            // Adapt after a dense burst so the next reader doesn't decode
            // and discard the same long prefix over and over.
            if resume > start { window = max(end - resume, window.scaled(by: 0.5)) }
            else if window < nominal { window = min(nominal, window.scaled(by: 1.25)) }
            end = resume
            progress(Double((last - end).flicks) / Double((last - first).flicks))
        }
        try Task.checkCancellation()
        guard after < last else { throw Failure.cannotRead }
        input.markAsFinished()
        writer.endSession(atSourceTime: (length - first).cm)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.cannotWrite }
    }

    private static func read(_ asset: AVURLAsset, track: AVAssetTrack, start: Time, end: Time,
                             pixelFormat: OSType) throws -> Batch {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start.cm, end: end.cm)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.cannotRead }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.cannotRead }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var batch = Batch()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isNumeric else { throw Failure.cannotRead }
            let time = Time(pts)
            // A sample spanning the start is owned by the earlier batch.
            guard time >= start, time < end else { continue }
            guard let buffer = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetPixelFormatType(buffer) == pixelFormat else { throw Failure.cannotRead }
            var padded = 0
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                padded += CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            }
            let cost = max(padded, CVPixelBufferGetDataSize(buffer))
            guard batch.append(buffer, time: time, cost: cost) else { throw Failure.cannotRead }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure.cannotRead }
        return batch
    }

    /// A valid CAF header alone does not tell us that its last samples survived.
    static func completeAudio(_ url: URL, length: Time) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.commonFormat == .pcmFormatFloat32,
              let frames = Int64(exactly: (length.seconds * file.fileFormat.sampleRate).rounded(.down)),
              frames > 0, file.length == frames, file.fileFormat.channelCount > 0,
              let revision = MediaFileIdentity.readOnWorker(url) else { return false }
        return revision.byteCount / (Int64(file.fileFormat.channelCount) * 4) >= frames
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
        guard let total = Int64(exactly: (length.seconds * sampleRate).rounded(.down)),
              total > 0 else { throw Failure.cannotRead }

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
        var staging = try ReverseAudioScratch(output: out, total: total, channels: channels)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0 else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard let at = Int64(exactly: (time * sampleRate).rounded()),
                  let block = CMSampleBufferGetDataBuffer(sample),
                  frames <= Int.max / frameBytes,
                  CMBlockBufferGetDataLength(block) == frames * frameBytes else { throw Failure.cannotRead }
            var data = Data(count: frames * frameBytes)
            let ok = data.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            guard ok == kCMBlockBufferNoErr else { throw Failure.cannotRead }
            try staging.append(data, at: at)
            progress(0.5 * Double(staging.written) / Double(total))
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure.cannotRead }
        try staging.finish()
        try out.close()

        // Backwards into the copy.
        try? FileManager.default.removeItem(at: url)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channels), interleaved: false) else { throw Failure.cannotWrite }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let input = try FileHandle(forReadingFrom: scratch)
        defer { try? input.close() }
        let chunk = ReverseAudioScratch.chunk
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
