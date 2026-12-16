import EditorCore
import Foundation

/// Undo, Home or a replacement timeline can retire a gesture while UIKit
/// still has touch events to deliver. Only its original edit may be finished.
@MainActor
struct TimelineDragSession {
    private let owner: EditorModel
    private let path: [UUID]
    private let token: Int
    private let original: Project

    init?(_ model: EditorModel) {
        guard !model.isDragging else { return nil }
        model.beginDrag()
        guard let token = model.activeDragToken else { return nil }
        self.owner = model
        self.path = model.timelinePath
        self.token = token
        self.original = model.project
    }

    func accepts(_ model: EditorModel) -> Bool {
        model === owner && token == owner.activeDragToken && path == owner.timelinePath
    }

    /// A valid move can still land back in the original gap. Only an actual
    /// committed change should leave the viewport at the new playhead.
    @discardableResult
    func finish(_ model: EditorModel?, action: String?) -> Bool {
        guard token == owner.activeDragToken else { return false }
        guard let action, let model, accepts(model), model.project != original else {
            owner.cancelDrag()
            return false
        }
        owner.endDrag(action)
        return true
    }
}
