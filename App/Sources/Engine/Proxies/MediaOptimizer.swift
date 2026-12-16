import AVFoundation
import EditorCore
import VideoToolbox

/// Optimised media: a constant-frame-rate copy of a phone or screen recording whose frames come at uneven times
/// (variable frame rate), which can make the preview stutter. The copy replaces the item's file (export reads it
/// too), so it is made at full size and a high data rate; its sound is copied over as it is.
enum MediaOptimizer {
    /// How many frames `frameTiming` reads at most: enough to tell, quick even for a long file.
    static let sampledFrames = 900

    /// The frame times of a video track (compressed samples only: nothing is decoded), up to `limit` frames, in
    /// presentation order. nil if they can't be read.
    static func frameTimes(asset: AVAsset, track: AVAssetTrack, limit: Int?, flag: JobFlag? = nil) -> [Time]? {
        guard flag?.isCancelled != true, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var times: [Time] = []
        while let sample = output.copyNextSampleBuffer() {
            if flag?.isCancelled == true { reader.cancelReading(); return nil }
            // A sample buffer can hold several frames.
            var count: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
            if count > 1 {
                var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
                CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
                times.append(contentsOf: timing.map(\.presentationTimeStamp).filter(\.isNumeric).map { Time($0) })
            } else {
                let t = CMSampleBufferGetPresentationTimeStamp(sample)
                if t.isNumeric, CMSampleBufferGetNumSamples(sample) > 0 { times.append(Time(t)) }
            }
            if let limit, times.count >= limit { reader.cancelReading(); return times.sorted() }
        }
        guard reader.status == .completed, flag?.isCancelled != true else {
            return nil
        }
        return times.sorted()
    }

    static func audioRanges(_ tracks: [AVAssetTrack]) async -> [TimeRange]? {
        var ranges: [TimeRange] = []
        for track in tracks {
            guard let range = try? await track.load(.timeRange), range.isValid,
                  range.start.isNumeric, range.end.isNumeric, range.duration > .zero else { return nil }
            ranges.append(TimeRange(start: Time(range.start), end: Time(range.end)))
        }
        return ranges
    }

    /// Allow up to two AAC packets at 44.1/48 kHz for priming and padding.
    /// The total movie length alone cannot show a shortened or shifted mic.
    static func matchesTiming(_ source: [TimeRange], output: [TimeRange]) -> Bool {
        let padding = Time(seconds: 0.05)
        func close(_ a: Time, _ b: Time) -> Bool { a >= b - padding && a <= b + padding }
        return source.count == output.count && zip(source, output).allSatisfy { before, after in
            !before.isEmpty && !after.isEmpty && close(before.start, after.start)
                && close(before.end, after.end) && close(before.duration, after.duration)
        }
    }

    /// Track IDs are local to each QuickTime file. Only rebind IDs after
    /// checking the saved order against the source and the written order
    /// against the labels attached to the corresponding passthrough inputs.
    static func matchesSource(_ saved: [MediaAudioStream], ids: [Int]) -> Bool {
        saved.count == ids.count && Set(ids).count == ids.count && saved.indices.allSatisfy {
            saved[$0].index == $0 && ids[$0] != 0 && saved[$0].trackID == ids[$0]
        }
    }

    static func trackNames(_ saved: [MediaAudioStream]) -> [String] {
        guard saved.count > 1 else { return [] }
        let names = saved.compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
        if Set(names).count == saved.count, !names.contains("") { return names }
        return saved.indices.map { "Track \($0 + 1)" }
    }

    static func verifiedStreams(_ saved: [MediaAudioStream], output: [MediaAudioStream]) -> [MediaAudioStream]? {
        guard saved.count == output.count, Set(output.map(\.trackID)).count == output.count else { return nil }
        let names = trackNames(saved)
        var result = saved
        for i in saved.indices {
            guard output[i].index == i, output[i].trackID != 0,
                  names.isEmpty || output[i].name == names[i] else { return nil }
            result[i].trackID = output[i].trackID
        }
        return result
    }

    /// Writes a constant-rate copy of `asset` to `url` (.mov): every frame of the copy shows the source frame that
    /// was on screen at its time, from the picture's own start to its end, so the copy lasts as long and its sound
    /// stays in step. Every sound track in `audio` is copied as it is, in order (a game recording's microphone and
    /// voice chat stay tracks of their own). The tracks' formats, transform and time range are loaded by the
    /// caller. Blocks: call it off the main thread.
    static func makeConstantRate(asset: AVAsset, video: AVAssetTrack, videoFormat: CMFormatDescription?,
                                 audio: [(track: AVAssetTrack, format: CMFormatDescription?)], trackNames: [String],
                                 traits: VideoTraits,
                                 transform: CGAffineTransform, range: CMTimeRange, audioEnd: Time,
                                 rate: FrameRate, to url: URL,
                                 flag: JobFlag, progress: @escaping (Double) -> Void) throws {
        guard range.isValid, range.duration.isNumeric, range.duration > .zero else { throw ProxyFailure.cantRead }
        guard let sourceTimes = frameTimes(asset: asset, track: video, limit: nil, flag: flag), !sourceTimes.isEmpty
        else { throw flag.isCancelled ? ProxyFailure.cancelled : ProxyFailure.cantRead }
        let start = Time(range.start)
        let map = FrameTiming.constantRateMap(sourceTimes: sourceTimes, start: start, duration: Time(range.duration), rate: rate)
        // For each source frame, the copy's frames that show it.
        var shownAt: [Int: [Int]] = [:]
        for (n, i) in map.enumerated() {
            if n.isMultiple(of: 1024), flag.isCancelled { throw ProxyFailure.cancelled }
            shownAt[i, default: []].append(n)
        }
        guard !flag.isCancelled else { throw ProxyFailure.cancelled }

        try? FileManager.default.removeItem(at: url)
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ProxyFailure.cantRead }
        let tenBit = traits.isHDR || traits.bitsPerComponent > 8
        let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { throw ProxyFailure.cantRead }
        reader.add(videoOut)
        // Compressed as it is: the sound isn't touched.
        var audioOuts: [(out: AVAssetReaderTrackOutput, format: CMFormatDescription?)] = []
        for (track, format) in audio {
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(out) else { throw ProxyFailure.cantRead }
            reader.add(out)
            audioOuts.append((out, format))
        }

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mov) } catch { throw ProxyFailure.cantWrite }
        // Well above the original's rate: the copy is what export reads from now on.
        let bits = max(20_000_000, traits.bitsPerSecond * 1.5)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bits,
            AVVideoExpectedSourceFrameRateKey: rate.framesPerSecond,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int(rate.framesPerSecond.rounded())),
        ]
        if tenBit { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: traits.width,
            AVVideoHeightKey: traits.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if let colour = colourProperties(of: videoFormat, transfer: traits.transfer) {
            settings[AVVideoColorPropertiesKey] = colour
        }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = transform
        // The copy's frames fall on whole ticks of the track's clock (1001/30000 s for 29.97).
        if rate.numerator > 0, rate.numerator <= Int64(Int32.max) { videoIn.mediaTimeScale = CMTimeScale(rate.numerator) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(videoIn) else { throw ProxyFailure.cantWrite }
        writer.add(videoIn)
        var audioPairs: [(input: AVAssetWriterInput, out: AVAssetReaderTrackOutput)] = []
        guard trackNames.isEmpty || trackNames.count == audioOuts.count else { throw ProxyFailure.cantWrite }
        for (index, pair) in audioOuts.enumerated() {
            let (out, format) = pair
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if !trackNames.isEmpty {
                let label = AVMutableMetadataItem()
                label.identifier = .quickTimeUserDataTrackName
                label.value = trackNames[index] as NSString
                input.metadata = [label]
            }
            guard writer.canAdd(input) else { throw ProxyFailure.cantWrite }
            writer.add(input)
            audioPairs.append((input, out))
        }

        guard reader.startReading() else { throw ProxyFailure.cantRead }
        guard writer.startWriting() else { throw ProxyFailure.cantWrite }
        writer.startSession(atSourceTime: min(.zero, range.start))

        let inputs = MediaWriterInputs(count: 1 + audioPairs.count)
        let queues = (0...audioPairs.count).map { DispatchQueue(label: "editor.optimise.input.\($0)", qos: .utility) }

        // The picture: source frames in order, each written at the copy's frames that show it.
        let sourceIndex = JobState(0)
        let pending = JobState<[(CVPixelBuffer, CMTime)]>([])
        let total = max(1, map.count)
        videoIn.requestMediaDataWhenReady(on: queues[0]) {
            while inputs.isOpen(0), videoIn.isReadyForMoreMediaData {
                if flag.isCancelled { inputs.fail(ProxyFailure.cancelled); return }
                // A held frame can cover thousands of output frames. Stop before
                // draining that backlog and avoid shifting the array on each write.
                if let (buffer, time) = pending.value.popLast() {
                    if !adaptor.append(buffer, withPresentationTime: time) { inputs.fail(writer.error ?? ProxyFailure.cantWrite); return }
                    continue
                }
                guard let sample = videoOut.copyNextSampleBuffer() else {
                    if inputs.isOpen(0), writer.status == .writing { videoIn.markAsFinished() }
                    inputs.finish(0)
                    return
                }
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
                // Frames that no frame of the copy shows are skipped.
                let index = sourceIndex.value
                sourceIndex.value += 1
                for n in (shownAt[index] ?? []).reversed() {
                    pending.value.append((frame, (start + rate.time(ofFrame: Int64(n))).cm))
                }
                if let last = shownAt[index]?.last { progress(Double(last + 1) / Double(total)) }
            }
        }
        // The sound, copied as it is, each track on a queue of its own.
        for (n, (audioIn, audioOut)) in audioPairs.enumerated() {
            let index = n + 1
            audioIn.requestMediaDataWhenReady(on: queues[index]) {
                while inputs.isOpen(index), audioIn.isReadyForMoreMediaData {
                    if flag.isCancelled { inputs.fail(ProxyFailure.cancelled); return }
                    guard let sample = audioOut.copyNextSampleBuffer() else {
                        if inputs.isOpen(index), writer.status == .writing { audioIn.markAsFinished() }
                        inputs.finish(index)
                        return
                    }
                    guard inputs.isOpen(index) else { return }
                    guard audioIn.append(sample) else {
                        inputs.fail(writer.error ?? ProxyFailure.cantWrite)
                        return
                    }
                }
            }
        }
        try inputs.wait(reader: reader, writer: writer, flag: flag, queues: queues, output: url)
        // Keep a microphone that outlasts the picture. Only the writer session
        // extends into the tail, never the constant-rate frame map above.
        writer.endSession(atSourceTime: max(range.end, audioEnd.cm))
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? ProxyFailure.cantWrite
        }
        progress(1)
    }

    /// A missing matrix or primaries tag must not discard a known HLG
    /// or PQ transfer. Use the same defaults as reverse and proxy writing.
    static func colourProperties(of format: CMFormatDescription?, transfer: TransferFunction?) -> [String: Any]? {
        if let hdr = ProxyMaker.hdrColorProperties(format: format, transfer: transfer) { return hdr }
        guard let format, let primaries = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
              let transferTag = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
              let matrix = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        else { return nil }
        return [AVVideoColorPrimariesKey: primaries, AVVideoTransferFunctionKey: transferTag, AVVideoYCbCrMatrixKey: matrix]
    }
}
