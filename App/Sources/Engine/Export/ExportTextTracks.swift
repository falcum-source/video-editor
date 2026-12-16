import AVFoundation
import EditorCore

/// A timed-text track an export adds to the video file: soft subtitles (players can turn them on and off) or the
/// markers as chapters. Both are 3GPP timed text ("tx3g", mov_text), which .mp4 and .mov hold; the bytes come from
/// the core (`TimedText`). Requested tracks must be accepted before writing.
struct ExportTextTrack {
    enum Role {
        case subtitles, chapters

        var unavailable: ExportError {
            switch self {
            case .subtitles:
                return .failed("Can’t embed switchable subtitles with these settings. Choose another file type or turn off Embed switchable subtitles and export an SRT file.")
            case .chapters:
                return .failed("Can’t link marker chapters to the video with these settings. Choose another file type or turn off Embed marker chapters.")
            }
        }
    }

    let role: Role
    let format: CMFormatDescription
    let mediaTimeScale: CMTimeScale
    /// Every sample, end to end over the exported range (timeline time, as the writer's session is).
    let samples: [CMSampleBuffer]
    /// ISO 639-2 code for the subtitle track ("und": not said).
    var languageCode: String = "und"

    var mediaType: AVMediaType { role == .subtitles ? .subtitle : .text }
}

enum ExportTextTracks {
    /// An automatic preset on a project without captions or markers has no text
    /// to add. Once a track is selected, never substitute another draft or drop it.
    static func make(_ settings: ExportSettings, project: Project, export: ResolvedExport,
                     supports: (ExportTextTrack.Role, AVFileType) -> Bool = canWrite,
                     convert: (ExportTextTrack.Role, [TimedText.Sample], Int, Int) -> ExportTextTrack? = track
    ) throws -> [ExportTextTrack] {
        var out: [ExportTextTrack] = []
        func add(_ role: ExportTextTrack.Role, _ samples: [TimedText.Sample]) throws {
            guard supports(role, export.fileType.avFileType) else { throw role.unavailable }
            // The tx3g length field holds 16 bits. TimedText would otherwise truncate it.
            guard samples.allSatisfy({ $0.text.utf8.count <= Int(UInt16.max) }) else {
                throw ExportError.failed(role == .subtitles
                    ? "A subtitle is too long to embed. Split it into shorter captions or turn off Embed switchable subtitles."
                    : "A chapter name is too long to embed. Shorten it or turn off Embed marker chapters.")
            }
            guard let result = convert(role, samples, export.width, export.height) else { throw role.unavailable }
            out.append(result)
        }

        if settings.embedSubtitles, settings.subtitleTrackID != nil || !project.captionTracks.isEmpty {
            let cues = CaptionExport.cues(in: project, trackID: settings.subtitleTrackID, window: export.range)
            guard !cues.isEmpty else {
                throw ExportError.failed("No enabled subtitles on the selected track in this range. Choose a track or range with text, or turn off Embed switchable subtitles.")
            }
            let samples = TimedText.samples(cues.map { (text: $0.text, range: $0.range) }, window: export.range)
            guard samples.filter({ !$0.text.isEmpty }).count == cues.count else {
                throw ExportError.failed("Some subtitles start together. Separate them on the timeline or turn off Embed switchable subtitles.")
            }
            try add(.subtitles, samples)
        }
        if settings.embedChapters {
            let samples = project.chapterSamples(window: export.range)
            if !samples.isEmpty { try add(.chapters, samples) }
        }
        return out
    }

    /// Check the actual writer after its other inputs are installed. A standalone
    /// capability probe cannot rule out conflicts with the requested combination.
    static func install(_ input: AVAssetWriterInput, role: ExportTextTrack.Role,
                        writer: AVAssetWriter, video: AVAssetWriterInput?) throws {
        guard writer.canAdd(input) else { throw role.unavailable }
        writer.add(input)
        if role == .chapters {
            let type = AVAssetTrack.AssociationType.chapterList.rawValue
            guard let video, video.canAddTrackAssociation(withTrackOf: input, type: type) else {
                throw role.unavailable
            }
            video.addTrackAssociation(withTrackOf: input, type: type)
        }
    }

    /// Some containers can accept an input but fail to retain a usable track.
    /// Check the finished file before it becomes available to share or the queue.
    static func verify(_ roles: [ExportTextTrack.Role], at url: URL) async throws {
        guard !roles.isEmpty else { return }
        let asset = AVURLAsset(url: url)
        for role in roles {
            do {
                switch role {
                case .subtitles:
                    let tracks = try await asset.loadTracks(withMediaType: .subtitle)
                    guard !tracks.isEmpty else { throw role.unavailable }
                case .chapters:
                    guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                        throw role.unavailable
                    }
                    let chapters = try await video.loadAssociatedTracks(ofType: .chapterList)
                    guard !chapters.isEmpty else { throw role.unavailable }
                }
            } catch {
                try Task.checkCancellation()
                throw role.unavailable
            }
        }
    }

    /// Whether this device's AVAssetWriter takes such a track in such a file (asked once per kind and file type).
    static func canWrite(_ role: ExportTextTrack.Role, fileType: AVFileType) -> Bool {
        let key = "\(role)-\(fileType.rawValue)"
        lock.lock(); defer { lock.unlock() }
        if let known = support[key] { return known }
        let answer = probe(role, fileType: fileType)
        support[key] = answer
        return answer
    }

    private static let lock = NSLock()
    private static var support: [String: Bool] = [:]

    private static func probe(_ role: ExportTextTrack.Role, fileType: AVFileType) -> Bool {
        guard let format = formatDescription(role, width: 1920, height: 1080) else { return false }
        // A writer that is never started makes no file.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: fileType) else { return false }
        let input = AVAssetWriterInput(mediaType: role == .subtitles ? .subtitle : .text, outputSettings: nil,
                                       sourceFormatHint: format)
        var video: AVAssetWriterInput?
        if role == .chapters {
            let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                           AVVideoWidthKey: 1920, AVVideoHeightKey: 1080]
            guard writer.canApply(outputSettings: settings, forMediaType: .video) else { return false }
            let picture = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            guard writer.canAdd(picture) else { return false }
            writer.add(picture)
            video = picture
            input.marksOutputTrackAsEnabled = false
        }
        do {
            try install(input, role: role, writer: writer, video: video)
            return true
        } catch { return false }
    }

    static func formatDescription(_ role: ExportTextTrack.Role, width: Int, height: Int) -> CMFormatDescription? {
        let bytes = TimedText.sampleDescription(width: width, height: height)
        var format: CMFormatDescription?
        let status = bytes.withUnsafeBufferPointer { buffer in
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault, bigEndianTextDescriptionData: buffer.baseAddress!, size: buffer.count,
                flavor: nil, mediaType: role == .subtitles ? kCMMediaType_Subtitle : kCMMediaType_Text,
                formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    private static func track(_ role: ExportTextTrack.Role, _ samples: [TimedText.Sample], width: Int,
                              height: Int) -> ExportTextTrack? {
        guard let format = formatDescription(role, width: width, height: height) else { return nil }
        // MP4 and MOV store each sample delta in 32 bits. A seven-second blank
        // already overflows at the editor's 705,600,000 ticks per second.
        let scale = timeScale(for: samples)
        var buffers: [CMSampleBuffer] = []
        for sample in samples {
            let info = timing(for: sample, scale: scale)
            guard info.duration > .zero else {
                if sample.text.isEmpty { continue }
                return nil
            }
            guard let buffer = sampleBuffer(sample, format: format, timing: info) else { return nil }
            buffers.append(buffer)
        }
        guard !buffers.isEmpty else { return nil }
        return ExportTextTrack(role: role, format: format, mediaTimeScale: scale, samples: buffers)
    }

    static func timeScale(for samples: [TimedText.Sample]) -> CMTimeScale {
        // All supported frame rates, including NTSC, land on whole ticks at 120 kHz.
        var scale: CMTimeScale = 120_000
        let longest = samples.map { $0.range.duration }.max() ?? .zero
        while scale > 1 && longest.cm.convertScale(scale, method: .roundAwayFromZero).value > Int64(UInt32.max) {
            scale = max(1, scale / 10)
        }
        return scale
    }

    static func timing(for sample: TimedText.Sample, scale: CMTimeScale) -> CMSampleTimingInfo {
        // Round shared boundaries in the same clock to avoid drift between cues.
        let start = sample.range.start.cm.convertScale(scale, method: .roundHalfAwayFromZero)
        let end = sample.range.end.cm.convertScale(scale, method: .roundHalfAwayFromZero)
        return CMSampleTimingInfo(duration: end - start, presentationTimeStamp: start, decodeTimeStamp: .invalid)
    }

    private static func sampleBuffer(_ sample: TimedText.Sample, format: CMFormatDescription,
                                     timing: CMSampleTimingInfo) -> CMSampleBuffer? {
        let bytes = TimedText.sampleData(sample.text)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: bytes.count)
        }
        guard copied == noErr else { return nil }
        var timing = timing
        var size = bytes.count
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                               formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                               sampleSizeArray: &size, sampleBufferOut: &buffer)
        return status == noErr ? buffer : nil
    }
}
