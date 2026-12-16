import EditorCore
import Foundation

// The open project as a whole: its settings and name, and letting go of it when it is closed.
extension EditorModel {
    /// Changes the frame's size, the frame rate or both (nil keeps one as it is), as one undo step. With a new frame
    /// rate every clip and marker moves to the nearest frame of it (`Project.changeSettings`). False, and nothing
    /// changes, for a size that isn't positive.
    @discardableResult
    func setProjectSettings(width: Int? = nil, height: Int? = nil, frameRate: FrameRate? = nil) -> Bool {
        let settings = project.settings
        if frameRate != nil && frameRate != settings.frameRate { snapshotBefore("Project settings") }
        var size: (width: Int, height: Int)?
        if width != nil || height != nil {
            size = (width: width ?? settings.width, height: height ?? settings.height)
        }
        return edit("Project settings") { try $0.changeSettings(size: size, rate: frameRate) }
    }

    /// Renames the open project, as one undo step. False for a name of nothing but spaces.
    @discardableResult
    func renameProject(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        return edit("Rename project") { $0.name = name }
    }

    /// After `close()`, for a project that is being left: the player lets go of its timeline (and the decoders
    /// and memory that go with it) and the timeline's thumbnails are dropped. Opening it again needs a new model.
    func release() {
        retire()
        mediaManager.editorReleased()
        player.load(nil)
        thumbnails.removeAll()
    }
}
