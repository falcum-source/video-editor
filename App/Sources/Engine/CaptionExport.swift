import EditorCore
import Foundation

/// Both subtitle files and soft tracks must omit individual disabled clips.
/// A hidden track can still be chosen explicitly for subtitles without burn-in.
enum CaptionExport {
    /// Never choose a hidden version or silently fall back to another draft.
    /// A user can still explicitly choose a hidden track for soft subtitles.
    static func selection(in tracks: [Track], explicit: UUID?) -> Track? {
        if let explicit { return tracks.first { $0.id == explicit } }
        guard let top = tracks.first(where: \.isCaptions) ?? tracks.first, !top.hidden else { return nil }
        return top
    }

    /// A share sheet reads its URL later. Another window can export a
    /// different track of the same name while that sheet is still open.
    static func write(_ text: String, name: String, format: SubtitleFormat) throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Subtitles-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = name.replacingOccurrences(of: "/", with: "-")
        let file = folder.appendingPathComponent(stem).appendingPathExtension(format.fileExtension)
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            return file
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    static func finishSharing(_ file: URL) {
        let files = FileManager.default
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().standardizedFileURL.path == files.temporaryDirectory.standardizedFileURL.path,
              folder.lastPathComponent.hasPrefix("Subtitles-"),
              UUID(uuidString: String(folder.lastPathComponent.dropFirst("Subtitles-".count))) != nil else { return }
        try? files.removeItem(at: folder)
    }

    static func cues(in project: Project, options: SubtitleOptions) -> [SubtitleCue] {
        guard let window = options.range.resolve(in: project) else { return [] }
        return cues(in: project, trackID: options.trackID, window: window,
                    shift: options.offset - window.start, keepStyling: options.keepStyling,
                    speakerNames: options.speakerNames)
    }

    /// Embedded samples use timeline time. Resolve the range and the track
    /// before filtering so disabling the last cue cannot shorten the export or
    /// silently select an older captions track.
    static func cues(in project: Project, trackID: UUID?, window: TimeRange,
                     shift: Time = .zero, keepStyling: Bool = false, speakerNames: [Int: String] = [:]) -> [SubtitleCue] {
        guard let id = trackID ?? selection(in: project.captionTracks, explicit: nil)?.id,
              let index = project.tracks.firstIndex(where: { $0.id == id }) else { return [] }
        var source = project
        if project.tracks[index].clips.contains(where: { !$0.isEnabled }) {
            source.tracks[index].clips.removeAll { !$0.isEnabled }
        }
        return source.subtitleCues(trackID: id, keepStyling: keepStyling, window: window,
                                   shift: shift, speakerNames: speakerNames)
    }
}
