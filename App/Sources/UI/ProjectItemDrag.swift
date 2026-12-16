import EditorCore
import SwiftUI

/// Project media already lives in the editor. Offer no file, URL or Photos
/// identifier, and never send a local drag through the external import flow.
struct ProjectItemDrag: ViewModifier {
    let model: EditorModel
    let itemID: UUID
    let source: MediaItem
    @EnvironmentObject private var zoom: TimelineZoom
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        if source.isEmptySequence {
            content
        } else {
            content
                .accessibilityHint("Add at the playhead or drag to the timeline.")
                .onDrag {
                    guard enabled, ProjectItemTransfer.ready(model),
                          model.project.mediaItem(source.id) == source else { return NSItemProvider() }
                    return ProjectItemTransfer.provider(model: model, item: itemID, source: source, session: zoom.mediaSession)
                }
        }
    }
}

enum ProjectItemTransfer {
    private static let prefix = "com.destinovacall.editor.project-item."

    static func type(session: UUID, kind: TrackKind) -> String {
        prefix + session.uuidString.lowercased() + "." + kind.rawValue
    }

    static func isProjectType(_ type: String) -> Bool { type.hasPrefix(prefix) }

    static func kind(types: [String], session: UUID) -> TrackKind? {
        guard types.count == 1 else { return nil }
        for kind in [TrackKind.audio, .video] where types[0] == type(session: session, kind: kind) { return kind }
        return nil
    }

    static func accepts(_ track: Track?, kind: TrackKind) -> Bool {
        guard let track else { return true } // Ruler or empty space uses automatic track choice.
        return !track.locked && track.kind == kind
    }

    struct Source {
        let project: Project
        let path: [UUID]
        let item: UUID
        let media: UUID

        func resolve(in current: Project, path active: [UUID]) -> UUID? {
            guard path == active, project == current, project.mediaItem(media) != nil,
                  item == media || project.panel.subclip(item)?.mediaID == media else { return nil }
            return item
        }
    }

    @MainActor static func ready(_ model: EditorModel) -> Bool {
        model.isOpen && !model.retired && !model.isImporting && !model.isDragging &&
            !model.isRecordingVoiceOver && !model.exporter.isExporting
    }

    @MainActor static func provider(model: EditorModel, item: UUID, source: MediaItem, session: UUID) -> NSItemProvider {
        let request = Source(project: model.rootProject, path: model.timelinePath, item: item, media: source.id)
        let provider = NSItemProvider()
        let type = type(session: session, kind: source.kind == .audio ? .audio : .video)
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { [weak model] complete in
            Task { @MainActor in
                // Resolve the handle only while the original project (including a
                // subclip's range) and the active sequence still match the drag.
                guard let model, ready(model),
                      let resolved = request.resolve(in: model.rootProject, path: model.timelinePath) else {
                    complete(nil, CocoaError(.userCancelled))
                    return
                }
                complete(Data(resolved.uuidString.utf8), nil)
            }
            return nil
        }
        return provider
    }
}
