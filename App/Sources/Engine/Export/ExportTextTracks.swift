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
        let buffers = samples.compactMap { sampleBuffer($0, format: format) }
        guard buffers.count == samples.count else { return nil }
        return ExportTextTrack(role: role, format: format, samples: buffers)
    }

    static func sampleBuffer(_ sample: TimedText.Sample, format: CMFormatDescription) -> CMSampleBuffer? {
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
        var timing = CMSampleTimingInfo(duration: sample.range.duration.cm, presentationTimeStamp: sample.range.start.cm,
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                               formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                               sampleSizeArray: &size, sampleBufferOut: &buffer)
        return status == noErr ? buffer : nil
    }
}
