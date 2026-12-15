import EditorCore
import Foundation

// Sliders, typed values and direct manipulation all edit the same frame.
// One gesture can affect several properties, only some of which may be animated.
enum ClipValues {
    static func apply(_ values: [ClipProperty: Double], to id: UUID, at time: Time,
                      name: String, model: EditorModel) {
        guard let selected = model.selection, values.values.allSatisfy(\.isFinite) else { return }
        let target = values.count == 1 && values[.volume] != nil ? model.soundClip(of: selected)?.id : selected
        guard let target, target == id || id == selected,
              let clip = model.project.clip(target), let location = model.project.locate(target),
              !model.project.tracks[location.track].locked else { return }
        let frame = model.project.settings.frameRate.snap(time)
        model.edit(name) { project in
            for (property, value) in values {
                let v = min(max(value, property.range.lowerBound), property.range.upperBound)
                if clip.keyframes[property].isEmpty {
                    try project.adjust(target) {
                        switch property {
                        case .scale: $0.transform.scale = v
                        case .rotation: $0.transform.rotation = v
                        case .x: $0.transform.x = v
                        case .y: $0.transform.y = v
                        case .opacity: $0.opacity = v
                        case .volume: $0.volume = v
                        }
                    }
                } else {
                    let track = KeyframeTrack.property(property)
                    let key = track.neighbours(in: clip, at: frame, project: project).current
                    try project.setKeyframe(property, of: target, at: frame, value: v, easing: key?.easing ?? .linear)
                }
            }
        }
    }
}
