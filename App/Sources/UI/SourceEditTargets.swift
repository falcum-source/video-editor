import EditorCore
import Foundation

/// A nil target deliberately leaves that stream out. Never reroute a stale selection.
struct SourceEditTargets {
    var video: UUID?
    var audio: UUID?

    func warning(in project: Project, mediaID: UUID) -> String? {
        guard let media = project.mediaItem(mediaID) else { return "Source unavailable." }
        guard video != nil || audio != nil else { return "Choose at least one unlocked track." }
        for (target, kind) in [(video, TrackKind.video), (audio, TrackKind.audio)] {
            guard let target else { continue }
            guard Project.fits(media, on: kind),
                  project.tracks.contains(where: { $0.id == target && $0.kind == kind && !$0.locked })
            else { return "A target is unavailable. Choose another track or turn it off." }
        }
        return nil
    }

    /// The engine intersects temporary marks with the saved subclip. Require an explicit
    /// update before expanding a subclip so the edit cannot silently land short.
    static func contains(_ span: TimeRange, item: UUID, in project: Project) -> Bool {
        guard let range = project.sourceRange(ofItem: item) else { return false }
        return range.start <= span.start && range.end >= span.end && span.duration >= project.settings.frameRate.frame
    }

    static func fitSpeed(_ span: TimeRange, in project: Project) -> Double? {
        guard let i = project.inPoint, let o = project.outPoint, o - i >= project.settings.frameRate.frame else {
            return nil
        }
        return Double(span.duration.flicks) / Double((o - i).flicks)
    }

    static func save(_ span: TimeRange, mediaID: UUID, in project: inout Project) throws {
        guard contains(span, item: mediaID, in: project) else { throw EditError.outOfRange }
        try project.setSourceIn(mediaID, span.start)
        // The inspector already shows the exclusive boundary, unlike the playhead.
        try project.setSourceOut(mediaID, span.end)
    }
}
