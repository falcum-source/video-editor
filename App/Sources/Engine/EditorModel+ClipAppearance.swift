import EditorCore
import Foundation

extension EditorModel {
    /// These commands come from a clip inspector. A delayed rename or menu
    /// choice must not apply to a different selection.
    @discardableResult
    func renameClip(_ id: UUID, to name: String?) -> Bool {
        guard selection == id, !isDragging else { return false }
        return proEdit("Rename clip") { try $0.renameClip(id, to: name) }
    }

    @discardableResult
    func setClipLabel(_ id: UUID, to label: ClipLabel?) -> Bool {
        guard selection == id, !isDragging else { return false }
        return proEdit("Label clip") { try $0.setClipLabel(id, to: label) }
    }

    @discardableResult
    func setClipEnabled(_ id: UUID, to enabled: Bool) -> Bool {
        guard selection == id, !isDragging, !isRecordingVoiceOver else { return false }
        player.pause()
        return proEdit(enabled ? "Enable clip" : "Disable clip") {
            try $0.setClipEnabled(id, to: enabled)
        }
    }
}
