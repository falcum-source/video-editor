import AVFoundation
import EditorCore
import Foundation

// Projects brought in from other editors (Core/Sources/EditorCore/Import): their media starts unlinked.
extension EditorModel {
    /// Attaches a file to an imported project's media item: copies it in, then points every clip that uses the item
    /// at it, as one undo step. Returns notes for the user (clips shortened or removed because the file is shorter
    /// or of another kind); nil, with `message` set, if the file couldn't be used. A security-scoped URL (Files app)
    /// is handled here.
    @MainActor
    func relink(mediaID: UUID, to url: URL) async -> [String]? {
        guard let wanted = project.mediaItem(mediaID) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let copied: MediaItem
        do {
            copied = try await library.importFile(at: url, name: wanted.name)
        } catch {
            message = "Couldn't use \(url.lastPathComponent): \(error.localizedDescription)"
            return nil
        }
        // EDL times are the source's own timecode: the file's start timecode says where its first frame is.
        var start: Time?
        if wanted.fileName.isEmpty, EditorModel.usesTimecode(mediaID, in: project) {
            start = await EditorModel.startTimecode(of: library.url(copied)) ?? .zero
        }
        // Opened under the imported item's id before the edit, so the timeline built after it already has the file.
        var opened = copied
        opened.id = mediaID
        await library.open([opened])
        var notes: [String] = []
        let done = edit("Relink \(wanted.name)") { project in
            notes = try project.relink(mediaID, to: copied, timecodeStart: start)
        }
        guard done else {
            try? FileManager.default.removeItem(at: library.url(copied))
            message = "\(url.lastPathComponent) can't be used for \(wanted.name)."
            return nil
        }
        return notes
    }

    /// The imported project's media that has no file yet.
    var unlinkedMedia: [MediaItem] { project.unlinkedMedia }

    /// Whether the importer said this item's source times are timecode (an EDL's). Remembered nowhere else: an
    /// EDL's clips start at a source time of an hour or more, far past any file's length.
    private static func usesTimecode(_ mediaID: UUID, in project: Project) -> Bool {
        let starts = project.tracks.flatMap(\.clips).filter { $0.mediaID == mediaID }.map(\.sourceStart)
        return starts.contains { $0 >= Time(seconds: 600) }
    }

    /// The first timecode of a file's timecode track, as a time, or nil when it has none.
    private static func startTimecode(of url: URL) async -> Time? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        reader.cancelReading()
        var frame: UInt32 = 0
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &frame) == kCMBlockBufferNoErr
        else { return nil }
        let frameDuration = CMTimeCodeFormatDescriptionGetFrameDuration(format)
        guard frameDuration.isNumeric, frameDuration.value > 0 else { return nil }
        let frames = Int64(UInt32(bigEndian: frame))
        return Time(CMTimeMultiply(frameDuration, multiplier: Int32(clamping: frames)))
    }
}
