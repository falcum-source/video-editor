import Combine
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
                    return ProjectItemTransfer.provider(model: model, item: itemID, source: source, zoom: zoom)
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
        return !track.locked && !track.hidden && track.kind == kind
    }

    struct Source {
        var project: Project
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

    /// Only the provider owns this drag. A random handle identifies this
    /// one gesture without putting any project or media IDs on the provider.
    final class Drag {
        let token = UUID()
        weak var owner: EditorModel?
        private(set) var source: Source
        private var changes: AnyCancellable?
        private var previousPanels: [ProjectPanel] = []
        let plan: TimelineMediaDrop

        init(owner: EditorModel, source: Source, plan: TimelineMediaDrop) {
            self.owner = owner
            self.source = source
            self.plan = plan
            // Refresh the exact snapshot for background panel reads only.
            // Any intervening edit or replacement file still cancels the drop.
            changes = owner.scannedPanel.sink { [weak self] change in
                guard let self, self.source.project == change.before else { return }
                self.previousPanels.append(change.before.panel)
                self.source.project = change.after
            }
        }

        // The timeline can still be displaying the previous panel until
        // SwiftUI updates. Check all other fields against the current view.
        func matches(_ displayed: Project?, _ current: Project) -> Bool {
            guard var displayed else { return false }
            if displayed == current { return true }
            guard previousPanels.contains(displayed.panel) else { return false }
            displayed.panel = current.panel
            return displayed == current
        }
    }

    @MainActor static func provider(model: EditorModel, item: UUID, source: MediaItem, zoom: TimelineZoom) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let plan = TimelineMediaDrop(project: model.project, item: item, media: source) else { return provider }
        let request = Source(project: model.rootProject, path: model.timelinePath, item: item, media: source.id)
        let drag = Drag(owner: model, source: request, plan: plan)
        zoom.projectDrag = drag
        let type = type(session: drag.token, kind: plan.kind)
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { complete in
            complete(Data(drag.token.uuidString.utf8), nil)
            return nil
        }
        return provider
    }
}
