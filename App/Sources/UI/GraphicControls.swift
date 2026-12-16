import Combine
import EditorCore
import SwiftUI

struct GraphicControls: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let graphic: GraphicContent
    @State private var selected: UUID?
    @State private var styling: GraphicShape?

    var body: some View {
        if let shape = graphic.shapes.first(where: { $0.id == selected }) ?? graphic.shapes.last {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Menu {
                        ForEach(Array(graphic.shapes.indices.reversed()), id: \.self) { index in
                            let layer = graphic.shapes[index]
                            Button("\(index + 1) · \(layer.kind.title)") { selected = layer.id }
                        }
                        Menu("Add layer") {
                            ForEach(ShapeKind.allCases, id: \.self) { kind in
                                Button(kind.title) {
                                    guard let new = GraphicContent.shape(kind).shapes.first else { return }
                                    update { $0.append(new) }
                                    selected = new.id
                                }
                            }
                        }
                        if graphic.shapes.count > 1 {
                            Button("Remove layer", role: .destructive) {
                                update { $0.removeAll { $0.id == shape.id } }
                            }
                        }
                    } label: {
                        Label(shape.kind.title, systemImage: "square.3.layers.3d")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Shape layers")
                    .accessibilityValue(shape.kind.title)
                    Button {
                        model.player.pause()
                        styling = shape
                    } label: {
                        Image(systemName: "paintpalette.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Shape style")
                }
                Divider()
                ShapeAdjustment(model: model, player: model.player, clip: clip, shape: shape)
                    .id(shape.id)
            }
            .font(.footnote.weight(.medium))
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .background(Color(red: 0.15, green: 0.17, blue: 0.21), in: RoundedRectangle(cornerRadius: 6))
            .sheet(item: $styling) { draft in
                GraphicStyleSheet(shape: draft) { value in
                    update { layers in
                        if let index = layers.firstIndex(where: { $0.id == value.id }), layers[index] == draft {
                            layers[index] = value
                        }
                    }
                }
            }
        }
    }

    private func update(_ change: (inout [GraphicShape]) -> Void) {
        guard model.selection == clip.id, var content = model.selectedGraphic else { return }
        model.player.pause()
        change(&content.shapes)
        model.setSelectedGraphic(content)
    }
}

private struct ShapeAdjustment: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let shape: GraphicShape
    @State private var selected = GraphicParameter.width
    @State private var dragging = false
    @State private var displayedFrame: Time?

    private var parameters: [GraphicParameter] {
        GraphicParameter.allCases.filter { parameter in
            switch parameter {
            case .cornerRadius: return shape.kind == .roundedRectangle
            case .strokeWidth: return shape.stroke != nil
            case .height: return !shape.kind.isOpen
            case .reveal: return !shape.revealFollowsClip
            default: return true
            }
        }
    }

    var body: some View {
        let parameter = parameters.contains(selected) ? selected : .width
        let rate = model.project.settings.frameRate
        let now = displayedFrame ?? rate.snap(player.time)
        let value = shape.value(parameter, at: clip.sourceTime(at: now))
        let keys = shape.parameters[parameter.rawValue]?.keyframes ?? []
        let near = KeyframeTrack.neighbours(keys, in: clip, at: now, project: model.project)
        let animated = !keys.isEmpty
        // An unanimated control needs only the clip boundaries for keyframe availability.
        let start = clip.start, end = clip.end
        let frames = player.clock.$time.map { stamp -> Time in
            let frame = rate.snap(stamp)
            if frame < start { return start - rate.frame }
            if frame > end { return end + rate.frame }
            return animated ? frame : start
        }.removeDuplicates()
        let inside = (clip.start...clip.end).contains(now)
        let rotation = parameter == .rotation
        let span = max(360, abs(value))
        let limits = rotation ? -span...span : parameter.range
        VStack(spacing: 0) {
            Menu {
                ForEach(parameters, id: \.self) { item in
                    Button(item.title) { selected = item }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(parameter.title)
                    Image(systemName: "chevron.down").font(.caption2)
                    Spacer(minLength: 0)
                    Text(rotation ? "\(Int(value.rounded()))°" : value.formatted(.percent.precision(.fractionLength(0...2))))
                        .monospacedDigit().foregroundStyle(Color.accentColor)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Shape parameter")
            .accessibilityValue(parameter.title)
            Slider(value: Binding(get: { value }, set: {
                player.pause()
                model.setShapeParameter(parameter, of: shape.id, in: clip.id, to: $0)
            }), in: limits, onEditingChanged: edit)
            .frame(minHeight: 44)
            .accessibilityLabel("Shape \(parameter.title)")
            .disabled(!inside && animated)
            HStack(spacing: 0) {
                arrow(near.previous, forward: false)
                Button {
                    player.pause()
                    if near.current != nil {
                        model.removeShapeKeyframe(parameter, of: shape.id, in: clip.id, at: now)
                    } else if keys.isEmpty {
                        model.setShapeKeyframing(true, parameter, of: shape.id, in: clip.id)
                    } else {
                        model.setShapeParameter(parameter, of: shape.id, in: clip.id, to: value)
                    }
                } label: {
                    Image(systemName: near.current == nil ? "diamond" : "diamond.fill")
                        .foregroundStyle(near.current == nil ? Color.accentColor : Color.yellow)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(near.current == nil ? "Add shape keyframe" : "Remove shape keyframe")
                .disabled(!inside)
                arrow(near.next, forward: true)
                Menu {
                    if let key = near.current, inside {
                        ForEach(Easing.presets, id: \.self) { style in
                            Button {
                                player.pause()
                                model.setShapeKeyframeEasing(style, parameter, of: shape.id, in: clip.id, at: now)
                            } label: {
                                if key.easing == style { Label(style.title, systemImage: "checkmark") }
                                else { Text(style.title) }
                            }
                        }
                    }
                    Button("Clear \(parameter.title) keyframes", role: .destructive) {
                        player.pause()
                        model.setShapeKeyframing(false, parameter, of: shape.id, in: clip.id)
                    }
                } label: {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(keys.isEmpty)
                .accessibilityLabel("Shape keyframe options")
                .accessibilityValue(near.current?.easing.title ?? "")
            }
        }
        .onReceive(frames) { frame in
            if displayedFrame != frame { displayedFrame = frame }
        }
        .onDisappear { edit(false) }
    }

    private func arrow(_ time: Time?, forward: Bool) -> some View {
        Button {
            if let time {
                player.pause()
                model.editorSeek(time)
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(time == nil)
        .accessibilityLabel(forward ? "Next shape keyframe" : "Previous shape keyframe")
    }

    private func edit(_ active: Bool) {
        if active && !dragging {
            player.pause()
            model.beginDrag()
            dragging = true
        } else if !active && dragging {
            dragging = false
            model.endDrag("Edit shape")
        }
    }
}
