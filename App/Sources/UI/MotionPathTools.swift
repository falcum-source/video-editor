import EditorCore
import SwiftUI

struct MotionPathTools: View {
    let model: EditorModel
    let clip: Clip

    var body: some View {
        let keys = clip.keyframes
        let enabled = keys.motionPath != nil
        let empty = keys.x.isEmpty && keys.y.isEmpty
        let frame = model.project.settings.frameRate.frame
        VStack(spacing: 0) {
            if empty && !enabled {
                Button {
                    model.player.pause()
                    let middle = model.project.settings.frameRate.snap(clip.start + clip.duration.scaled(by: 0.5))
                    let x = clip.transform.x
                    let y = clip.transform.y
                    model.edit("Create motion arc") { project in
                        try project.setKeyframe(.x, of: clip.id, at: clip.start, value: x - 0.25)
                        try project.setKeyframe(.x, of: clip.id, at: middle, value: x)
                        try project.setKeyframe(.x, of: clip.id, at: clip.end - frame, value: x + 0.25)
                        try project.setKeyframe(.y, of: clip.id, at: clip.start, value: y)
                        try project.setKeyframe(.y, of: clip.id, at: middle, value: y - 0.15)
                        try project.setKeyframe(.y, of: clip.id, at: clip.end - frame, value: y)
                        try project.setMotionPath(true, of: clip.id)
                    }
                } label: {
                    Label("Create motion arc", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(StudioButton())
                .disabled(clip.duration < frame.scaled(by: 4))
                .accessibilityHint("Adds a left-to-right arc across this clip using three position keyframes.")
            } else {
                Toggle("Motion path", isOn: Binding(get: { enabled }, set: { on in
                    model.player.pause()
                    model.setMotionPath(on, of: clip.id)
                }))
                .frame(minHeight: 44)
                .accessibilityIdentifier("motion.path")
                if enabled && keys.followsMotionPath {
                    HStack {
                        Menu {
                            ForEach(SpatialInterpolation.allCases, id: \.self) { kind in
                                Button(kind.title) {
                                    model.player.pause()
                                    let times = keys.x.map { clip.timelineTime(atSource: $0.time) }
                                    model.setSpatialInterpolation(kind, of: clip.id, at: times)
                                }
                            }
                        } label: {
                            Label("Curve", systemImage: "point.3.connected.trianglepath.dotted")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Interpolation for all path points")
                        if keys.x.count > 2 {
                            let even = keys.x.dropFirst().dropLast().allSatisfy { $0.spatial?.roving == true }
                            Toggle("Even speed", isOn: Binding(get: { even }, set: { on in
                                model.player.pause()
                                model.setMotionPathRoving(on, of: clip.id)
                            }))
                            .frame(minHeight: 44)
                        }
                    }
                    Text("Drag a point or its handles in the preview. Tap a point to seek.")
                        .font(.caption).foregroundStyle(Studio.muted)
                } else if keys.x.count + keys.y.count < 2 || enabled {
                    Text("Add a position keyframe at another time.").font(.caption).foregroundStyle(Studio.muted)
                }
            }
        }
        .disabled(model.isDragging)
    }
}
