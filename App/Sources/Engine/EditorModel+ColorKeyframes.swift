import EditorCore
import Foundation

extension EditorModel {
    /// Sliders wrap their updates in beginDrag/endDrag so one gesture is one undo step.
    /// Core snaps the playhead to a frame and converts to source time for animated values.
    @discardableResult
    func editorSetColorValue(_ p: ColorParameter, _ value: Double) -> Bool {
        editSelectedColor("Adjust \(p.title)") { project, id, time in
            try project.setColorValue(p, value, of: id, at: time)
        }
    }

    @discardableResult
    func editorSetColorKeyframing(_ p: ColorParameter, _ on: Bool) -> Bool {
        editSelectedColor(on ? "Animate \(p.title)" : "Stop animating \(p.title)") { project, id, time in
            try project.setColorKeyframing(p, on, of: id, at: time)
        }
    }

    @discardableResult
    func editorSetColorKeyframeEasing(_ p: ColorParameter, _ easing: Easing) -> Bool {
        editSelectedColor("Keyframe easing", insideClip: true) { project, id, time in
            try project.setColorKeyframeEasing(p, easing, of: id, at: time)
        }
    }

    @discardableResult
    func editorRemoveColorKeyframe(_ p: ColorParameter) -> Bool {
        editSelectedColor("Remove keyframe", insideClip: true) { project, id, time in
            try project.removeColorKeyframe(p, of: id, at: time)
        }
    }

    private func editSelectedColor(_ name: String, insideClip: Bool = false,
                                   _ change: (inout Project, UUID, Time) throws -> Void) -> Bool {
        guard let id = selection else { return false }
        let time = player.time
        return edit(name) { project in
            guard let at = project.locate(id), project.tracks[at.track].kind == .video else {
                throw EditError.wrongTrackKind
            }
            // Easing and removal must not reach a key retained outside a trimmed clip.
            if insideClip {
                let clip = project.tracks[at.track].clips[at.clip]
                guard (clip.start...clip.end).contains(project.settings.frameRate.snap(time)) else {
                    throw EditError.outOfRange
                }
            }
            try change(&project, id, time)
        }
    }
}
