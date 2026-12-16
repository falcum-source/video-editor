import EditorCore
import Foundation

/// Values are in the same units as the single-clip sliders. A fade is a
/// count of project frames, never a fraction of the selected clip's length.
enum SharedClipAdjustment: Hashable {
    case motion(ClipProperty)
    case fadeIn, fadeOut

    static let motionRows: [Self] = [.motion(.scale), .motion(.x), .motion(.y), .motion(.rotation), .motion(.opacity)]
    static let fadeRows: [Self] = [.fadeIn, .fadeOut]

    var title: String {
        switch self {
        case .motion(let property): return property.title
        case .fadeIn: return "Fade in"
        case .fadeOut: return "Fade out"
        }
    }

    var reset: Double {
        switch self {
        case .motion(.opacity), .motion(.scale): return 1
        default: return 0
        }
    }

    func limits(_ selection: EffectSelection, rate: FrameRate) -> ClosedRange<Double> {
        switch self {
        case .motion(.scale): return 0.01...4
        case .motion(.x), .motion(.y): return -1...1
        case .motion(.rotation): return -180...180
        case .motion: return 0...1
        case .fadeIn, .fadeOut:
            let room = selection.clips.lazy.map { clip in
                clip.duration - (self == .fadeIn ? clip.fadeOut : clip.fadeIn)
            }.min() ?? .zero
            return 0...Double(rate.frameIndex(at: rate.floor(max(.zero, room))))
        }
    }

    func animatedClip(_ selection: EffectSelection) -> Clip? {
        guard case .motion(let property) = self else { return nil }
        return selection.clips.first { !$0.keyframes[property].isEmpty }
    }

    func read(_ selection: EffectSelection, rate: FrameRate, at time: Time) -> (value: Double, mixed: Bool) {
        let frame = rate.snap(time)
        func read(_ clip: Clip) -> Double {
            switch self {
            case .fadeIn: return Double(rate.frameIndex(at: clip.fadeIn))
            case .fadeOut: return Double(rate.frameIndex(at: clip.fadeOut))
            case .motion(let property): return clip.value(of: property, at: frame.clamped(clip.start, clip.end))
            }
        }
        let first = read(selection.clips[0])
        return (first, selection.clips.dropFirst().contains { abs(read($0) - first) > 1e-6 })
    }

    func restriction(_ selection: EffectSelection, rate: FrameRate, at time: Time) -> String? {
        if selection.blocked { return "Show and unlock the selected video tracks." }
        guard case .motion(let property) = self else { return nil }
        let frame = rate.snap(time)
        for clip in selection.clips {
            // Position on a spatial path is a pair of coordinates with shared
            // timing and roving handles. Keep it in the existing path editor.
            if (property == .x || property == .y), clip.keyframes.motionPath != nil {
                return "Edit motion paths one clip at a time."
            }
            if !clip.keyframes[property].isEmpty, !(clip.start...clip.end).contains(frame) {
                return "Move inside all keyed clips or edit one clip."
            }
        }
        return nil
    }

    /// During a drag the previous sample may have reached History before
    /// SwiftUI refreshes the binding. Accept only this row's own changes.
    private func sameTarget(_ live: Clip, original: Clip) -> Bool {
        var comparison = live
        switch self {
        case .fadeIn: comparison.fadeIn = original.fadeIn
        case .fadeOut: comparison.fadeOut = original.fadeOut
        case .motion(let property):
            if original.keyframes[property].isEmpty {
                switch property {
                case .scale: comparison.transform.scale = original.transform.scale
                case .rotation: comparison.transform.rotation = original.transform.rotation
                case .x: comparison.transform.x = original.transform.x
                case .y: comparison.transform.y = original.transform.y
                case .opacity: comparison.opacity = original.opacity
                case .volume: return false
                }
            } else {
                guard !live.keyframes[property].isEmpty else { return false }
                comparison.keyframes[property] = original.keyframes[property]
            }
        }
        return comparison == original
    }

    /// Always called inside the editor's one undoable transaction.
    func apply(_ value: Double, to selection: EffectSelection, in project: inout Project,
               at time: Time, dragging: Bool = false) throws {
        let rate = project.settings.frameRate
        let frame = rate.snap(time)
        guard selection.projectID == project.id, !selection.blocked,
              let current = EffectSelection(project: project, path: selection.path, primary: selection.primary,
                                            chosen: selection.chosen), !current.blocked,
              current.clips.count == selection.clips.count else { throw EditError.trackLocked }
        guard current == selection || (dragging && zip(current.clips, selection.clips).allSatisfy({ sameTarget($0, original: $1) })),
              self != .motion(.volume), value.isFinite, limits(current, rate: rate).contains(value),
              restriction(current, rate: rate, at: frame) == nil else { throw EditError.outOfRange }
        for clip in current.clips {
            if case .motion(let property) = self, !clip.keyframes[property].isEmpty {
                let key = clip.keyframes[property].first { project.hasKeyframe([$0], of: clip, at: frame) }
                if let key, key.temporal != nil {
                    // Setting easing would rebuild hand-edited temporal handles.
                    // Moving just the value is safe only on an exact round trip.
                    let moved = try project.moveKeyframes(.clip(property), of: clip.id, at: [frame],
                                                          by: .zero, valueBy: value - key.value)
                    guard moved.count == 1, let changed = project.clip(clip.id),
                          changed.keyframes[property].map(\.time) == clip.keyframes[property].map(\.time),
                          changed.keyframes[property].contains(where: { $0.time == key.time && abs($0.value - value) < 1e-8 })
                    else { throw EditError.outOfRange }
                } else {
                    try project.setKeyframe(property, of: clip.id, at: frame, value: value, easing: key?.easing ?? .linear)
                }
            } else {
                try project.adjust(clip.id) { picture in
                    switch self {
                    case .fadeIn: picture.fadeIn = rate.time(ofFrame: Int64(value.rounded()))
                    case .fadeOut: picture.fadeOut = rate.time(ofFrame: Int64(value.rounded()))
                    case .motion(.scale): picture.transform.scale = value
                    case .motion(.rotation): picture.transform.rotation = value
                    case .motion(.x): picture.transform.x = value
                    case .motion(.y): picture.transform.y = value
                    case .motion(.opacity): picture.opacity = value
                    case .motion(.volume): break
                    }
                }
            }
        }
    }
}
