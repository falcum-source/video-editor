import EditorCore
import Foundation

/// Undo, Home and gesture cancellation can end a drag before SwiftUI sends
/// the control its final callback. Only the gesture that started this edit may
/// write to it, finish it or move the playhead on release.
@MainActor
struct KeyframeDragSession {
    private let owner: EditorModel
    private let selection: UUID?
    private let frame: Time
    private let token: Int
    private let clip: UUID
    private let property: KeyframedProperty

    /// A graph can outlive the inspector row that presented it. A linked
    /// sound inspector still targets its own clip under a picture selection.
    static func isFocused(_ model: EditorModel, clip: UUID) -> Bool {
        guard !model.retired, let selected = model.selection else { return false }
        return selected == clip || model.soundClip(of: selected)?.id == clip
    }

    init?(_ model: EditorModel, clip: UUID, property: KeyframedProperty) {
        guard !model.isDragging, Self.isFocused(model, clip: clip) else { return nil }
        model.player.pause()
        model.beginDrag()
        guard let token = model.activeDragToken else { return nil }
        owner = model
        selection = model.selection
        frame = model.project.settings.frameRate.snap(model.player.time)
        self.token = token
        self.clip = clip
        self.property = property
    }

    func accepts(_ model: EditorModel, clip: UUID, property: KeyframedProperty) -> Bool {
        owner === model && !model.retired && token == owner.activeDragToken && selection == owner.selection
            && self.clip == clip && self.property == property
            && model.project.settings.frameRate.snap(model.player.time) == frame
    }

    func finish(_ model: EditorModel, clip: UUID, property: KeyframedProperty, action: String?) -> Bool {
        guard token == owner.activeDragToken else { return false }
        guard let action, accepts(model, clip: clip, property: property) else {
            owner.cancelDrag()
            return false
        }
        owner.endDrag(action)
        return true
    }
}
