import AVFoundation
import EditorCore

/// What one render needs: the built timeline (with the export's size and frame rate already in its video
/// composition), the stretch to render and the writer's settings.
struct ExportRequest {
    /// A composition: its tracks are known without loading, so they can be asked for at once.
    let asset: AVComposition
    /// nil: sound only.
    let videoComposition: AVVideoComposition?
    let audioMix: AVAudioMix?
    let timeRange: CMTimeRange
    let url: URL
    let fileType: AVFileType
    /// The writer's picture settings; nil for sound only.
    let videoSettings: [String: Any]?
    /// The writer's sound settings and the PCM the reader hands it; nil for no sound.
    let audioSettings: [String: Any]?
    let readerAudioSettings: [String: Any]?
    /// The pixels the reader hands the video encoder: BGRA for SDR, 10-bit YCbCr for HDR (`ExportFormats`).
    var readerPixelFormat: OSType = kCVPixelFormatType_32BGRA
    /// Gain and true-peak limit on the finished sound (a loudness target); nil: as mixed.
    var audioFinish: AudioFinish? = nil
    /// Soft subtitles and chapters (ExportTextTracks.swift); all requested tracks are required.
    var textTracks: [ExportTextTrack] = []
    /// Only for finished exports with audio, never the picture preview cache.
    var audioSources: ExportAudioSources?
}

/// Renders a request with AVAssetReader (the compositor draws each frame through the video composition, the audio
/// mix and its effect taps make the sound) into AVAssetWriter (the encoders). Not reusable: one `run` each.
final class ExportRenderer: @unchecked Sendable {
    enum Failure: Error {
        case noVideo, noSound
        case cannotAdd(AVMediaType)
        case reading(Error?), writing(Error?)
    }

    private let request: ExportRequest
    /// Called on a background queue with 0…1, at most about 20 times a second.
    var onProgress: ((Double) -> Void)?

    private let lock = NSLock()
    private var cancelled = false
    private var failedText: ExportTextTrack.Role?
    private var failedAppend = false
    private var failedFinish = false
    private var paused = false
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var lastReport: CFAbsoluteTime = 0
    /// One for each input: ends it once (whichever of the input's queue, a cancel or a failure gets there first).
    private var ends: [PairEnd] = []

    init(_ request: ExportRequest) { self.request = request }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    private var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return paused }

    func cancel() {
        lock.lock(); cancelled = true; let reader = reader; lock.unlock()
        reader?.cancelReading()
        // A side waiting for the writer may never be asked again: both are ended here. The writer itself is
        // cancelled once neither appends any more.
        endAll()
    }

    private func endAll() {
        lock.lock(); let ends = ends; lock.unlock()
        ends.forEach { $0.run(markFinished: false) }
    }

    /// While paused, no more frames are asked for (the app is going to the background, where the graphics chip may
    /// not be used). What is already being drawn finishes.
    func setPaused(_ value: Bool) {
        lock.lock(); paused = value; lock.unlock()
    }

    /// Renders the whole request. Throws `CancellationError` when cancelled (the file is removed then, and on
    /// failure).
    func run() async throws {
        try await withTaskCancellationHandler {
            try await request.audioSources?.verify()
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                do {
                    try start { result in done.resume(with: result) }
                } catch {
                    try? FileManager.default.removeItem(at: request.url)
                    done.resume(throwing: error)
                }
            }
            do {
                try await ExportTextTracks.verify(request.textTracks.map(\.role), at: request.url)
                try await request.audioSources?.verify()
                guard !isCancelled else { throw CancellationError() }
                onProgress?(1)
            } catch {
                try? FileManager.default.removeItem(at: request.url)
                throw error
            }
        } onCancel: {
            cancel()
        }
    }

    private func start(_ finished: @escaping (Result<Void, Error>) -> Void) throws {
        let files = FileManager.default
        // The writer refuses to write over a file.
        try? files.removeItem(at: request.url)

        let reader = try AVAssetReader(asset: request.asset)
        reader.timeRange = request.timeRange
        let writer = try AVAssetWriter(outputURL: request.url, fileType: request.fileType)
        // .mp4: the index at the front, so the video starts playing before it is fully downloaded.
        writer.shouldOptimizeForNetworkUse = request.fileType == .mp4

        var pairs: [(output: AVAssetReaderOutput, input: AVAssetWriterInput, isVideo: Bool)] = []
        /// The sound's loudness finish, when asked for (ExportAudioFinish.swift).
        let finisher = request.audioFinish.map(ExportAudioFinisher.init)

        if let composition = request.videoComposition, let settings = request.videoSettings {
            let tracks = request.asset.tracks(withMediaType: .video)
            guard !tracks.isEmpty else { throw Failure.noVideo }
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: request.readerPixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
            output.videoComposition = composition
            output.alwaysCopiesSampleData = false
            // Reject unsupported combinations (for example 10-bit HEVC at this size) before
            // constructing an input, which can raise an Objective-C exception for invalid settings.
            guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure.cannotAdd(.video) }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output) else { throw Failure.cannotAdd(.video) }
            guard writer.canAdd(input) else { throw Failure.cannotAdd(.video) }
            reader.add(output); writer.add(input)
            pairs.append((output, input, true))
        }

        if let settings = request.audioSettings {
            let tracks = request.asset.tracks(withMediaType: .audio)
            if tracks.isEmpty {
                // A video with no sound on the timeline is fine; a soundtrack export isn't.
                if request.videoComposition == nil || request.audioSources?.inputs.isEmpty == false { throw Failure.noSound }
            } else {
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: request.readerAudioSettings)
                output.audioMix = request.audioMix
                // Speed changes and ramps keep the sound's pitch, as in the preview.
                output.audioTimePitchAlgorithm = .spectral
                output.alwaysCopiesSampleData = false
                guard writer.canApply(outputSettings: settings, forMediaType: .audio) else { throw Failure.cannotAdd(.audio) }
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
                input.expectsMediaDataInRealTime = false
                guard reader.canAdd(output) else { throw Failure.cannotAdd(.audio) }
                guard writer.canAdd(input) else { throw Failure.cannotAdd(.audio) }
                reader.add(output); writer.add(input)
                pairs.append((output, input, false))
            }
        }
        guard !pairs.isEmpty else { throw request.videoComposition == nil ? Failure.noSound : Failure.noVideo }

        // Text tracks: their samples are all made beforehand and fed like the others, on their own queue.
        var texts: [(input: AVAssetWriterInput, track: ExportTextTrack)] = []
        for track in request.textTracks {
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: track.format)
            input.expectsMediaDataInRealTime = false
            input.mediaTimeScale = track.mediaTimeScale
            input.languageCode = track.languageCode
            // A chapter track isn't shown as a track of its own: players read it through the video's association.
            if track.role == .chapters { input.marksOutputTrackAsEnabled = false }
            try ExportTextTracks.install(input, role: track.role, writer: writer,
                                         video: pairs.first(where: \.isVideo)?.input)
            texts.append((input, track))
        }

        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        self.reader = reader; self.writer = writer
        lock.unlock()

        guard reader.startReading() else { throw Failure.reading(reader.error) }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw Failure.writing(writer.error)
        }
        // The file starts at 0 whatever part of the timeline it holds.
        writer.startSession(atSourceTime: request.timeRange.start)

        let group = DispatchGroup()
        // Progress follows the picture when there is one (sound runs ahead of it).
        let progressFromVideo = pairs.contains { $0.isVideo }
        let queues = pairs.map {
            DispatchQueue(label: $0.isVideo ? "editor.export.video" : "editor.export.audio", qos: .userInitiated)
        }
        let ends: [PairEnd] = pairs.map { pair in
            group.enter()
            return PairEnd(pair.input) { group.leave() }
        }
        let textQueues = texts.map { _ in DispatchQueue(label: "editor.export.text", qos: .userInitiated) }
        let textEnds: [PairEnd] = texts.map { text in
            group.enter()
            return PairEnd(text.input) { group.leave() }
        }
        lock.lock(); self.ends = ends + textEnds; lock.unlock()
        for (index, pair) in pairs.enumerated() {
            let end = ends[index], queue = queues[index]
            pair.input.requestMediaDataWhenReady(on: queue) { [self] in
                while pair.input.isReadyForMoreMediaData {
                    while isPaused && !isCancelled { Thread.sleep(forTimeInterval: 0.1) }
                    let next: CMSampleBuffer?
                    if !pair.isVideo, let finisher {
                        do {
                            next = try finisher.next(from: pair.output, reader: reader)
                        } catch {
                            lock.lock(); failedFinish = true; lock.unlock()
                            reader.cancelReading()
                            endAll(); return
                        }
                    } else {
                        next = reader.status == .reading ? pair.output.copyNextSampleBuffer() : nil
                    }
                    guard !isCancelled, let sample = next else {
                        // Marked finished only here, on its own queue: never while an append may be going on.
                        end.run(markFinished: writer.status == .writing && !isCancelled); return
                    }
                    if pair.isVideo == progressFromVideo { report(sample) }
                    if !pair.input.append(sample) {
                        // An append rejection is final even if the writer still
                        // reports .writing when both queues have drained.
                        lock.lock(); failedAppend = true; lock.unlock()
                        reader.cancelReading()
                        endAll(); return
                    }
                }
            }
        }

        for (index, text) in texts.enumerated() {
            let end = textEnds[index]
            var next = 0
            text.input.requestMediaDataWhenReady(on: textQueues[index]) { [self] in
                while text.input.isReadyForMoreMediaData {
                    guard !isCancelled, next < text.track.samples.count, writer.status == .writing else {
                        end.run(markFinished: writer.status == .writing && !isCancelled); return
                    }
                    if !text.input.append(text.track.samples[next]) {
                        lock.lock()
                        failedText = text.track.role
                        lock.unlock()
                        reader.cancelReading()
                        endAll(); return
                    }
                    next += 1
                }
            }
        }

        // Cancellation may have run before the input completion handlers were installed. A writer
        // with no more capacity may never invoke its callbacks to drain the group.
        if isCancelled { endAll() }

        group.notify(queue: .global(qos: .userInitiated)) { [self] in
            let url = request.url
            // A side ended by a cancel or failure may still be in its last append: let it get out first.
            (queues + textQueues).forEach { $0.sync {} }
            if isCancelled {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                finished(.failure(CancellationError()))
                return
            }
            if failedAppend || writer.status == .failed {
                let error = writer.error
                reader.cancelReading()
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                finished(.failure(Failure.writing(error)))
                return
            }
            if let failedText {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                finished(.failure(failedText.unavailable))
                return
            }
            if failedFinish {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                finished(.failure(ExportError.failed("Couldn’t apply the loudness target to the complete soundtrack. Check the recording and export again.")))
                return
            }
            // An interrupted reader can return nil without reaching EOF.
            if reader.status != .completed {
                let error = reader.error
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                finished(.failure(Failure.reading(error)))
                return
            }
            writer.finishWriting { [self] in
                if writer.status == .completed, !self.isCancelled {
                    finished(.success(()))
                } else {
                    try? FileManager.default.removeItem(at: url)
                    finished(.failure(self.isCancelled ? CancellationError() : Failure.writing(writer.error)))
                }
            }
        }
    }

    private func report(_ sample: CMSampleBuffer) {
        let range = request.timeRange
        guard range.duration.seconds > 0 else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard time.isNumeric else { return }
        let length = CMSampleBufferGetDuration(sample)
        if length.isNumeric { time = time + length }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let due = now - lastReport >= 0.05
        if due { lastReport = now }
        lock.unlock()
        guard due else { return }
        let fraction = (time - range.start).seconds / range.duration.seconds
        onProgress?(min(max(fraction, 0), 0.999))
    }
}

/// Ends one input once, from whichever thread gets there first (its own queue, a cancel or a failure).
private final class PairEnd: @unchecked Sendable {
    private let lock = NSLock()
    private let input: AVAssetWriterInput
    private var leave: (() -> Void)?

    init(_ input: AVAssetWriterInput, leave: @escaping () -> Void) { self.input = input; self.leave = leave }

    func run(markFinished: Bool) {
        lock.lock(); let leave = self.leave; self.leave = nil; lock.unlock()
        guard let leave else { return }
        if markFinished { input.markAsFinished() }
        leave()
    }
}
