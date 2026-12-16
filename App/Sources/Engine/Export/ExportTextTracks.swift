import AVFoundation
import EditorCore

/// A timed-text track an export adds to the video file: soft subtitles (players can turn them on and off) or the
/// markers as chapters. Both are 3GPP timed text ("tx3g", mov_text), which .mp4 and .mov hold; the bytes come from
/// the core (`TimedText`). The writer is asked whether it takes the track; when it doesn't, the file is made
/// without it.
struct ExportTextTrack {
    enum Role { case subtitles, chapters }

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
    /// The text tracks a video export asks for, made from the project (with its captions, also when they are
    /// hidden from the picture). Empty when none was asked for, the writer can't take them, or there is nothing
    /// to put in them.
    static func make(_ settings: ExportSettings, project: Project, export: ResolvedExport) -> [ExportTextTrack] {
        var out: [ExportTextTrack] = []
        let fileType = export.fileType.avFileType
        if settings.embedSubtitles, canWrite(.subtitles, fileType: fileType) {
            let cues = project.subtitleCues(trackID: settings.subtitleTrackID, keepStyling: false, window: export.range)
            if !cues.isEmpty {
                let samples = TimedText.samples(cues.map { (text: $0.text, range: $0.range) }, window: export.range)
                if let track = track(.subtitles, samples, width: export.width, height: export.height) {
                    out.append(track)
                }
            }
        }
        if settings.embedChapters, canWrite(.chapters, fileType: fileType) {
            let samples = project.chapterSamples(window: export.range)
            if !samples.isEmpty, let track = track(.chapters, samples, width: export.width, height: export.height) {
                out.append(track)
            }
        }
        return out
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
        return writer.canAdd(input)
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
            guard info.duration > .zero else { continue }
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
