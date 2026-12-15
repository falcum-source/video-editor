import EditorCore
import SwiftUI

struct SpeedRampEditor: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SpeedRampDraft
    @State private var message: String?

    init(model: EditorModel, clip: Clip) {
        self.model = model
        _draft = State(initialValue: SpeedRampDraft(clip: clip, rate: model.project.settings.frameRate))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") { dismiss() }.frame(minHeight: 44)
                Spacer()
                Text("Speed ramp").font(.headline)
                Spacer()
                Button("Apply") {
                    guard model.selectedClip == draft.clip, model.project.settings.frameRate == draft.rate else {
                        message = "Clip changed. Reopen this editor."
                        return
                    }
                    model.player.pause()
                    if model.setSpeedRamp(draft.keys) { dismiss() }
                    else { message = "Check linked tracks, locks and available space." }
                }.frame(minHeight: 44).accessibilityIdentifier("speed.apply")
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    SpeedRampPlot(draft: $draft)
                    HStack(spacing: 2) {
                        Button { draft.select(draft.index - 1) } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }.disabled(draft.index == 0).accessibilityLabel("Previous speed key")
                        Text("Key \(draft.index + 1) of \(draft.keys.count)")
                            .monospacedDigit().frame(maxWidth: .infinity)
                        Button { draft.select(draft.index + 1) } label: {
                            Image(systemName: "chevron.right").frame(width: 44, height: 44)
                        }.disabled(draft.index == draft.keys.count - 1).accessibilityLabel("Next speed key")
                        Button { draft.remove() } label: {
                            Image(systemName: "minus.circle").frame(width: 44, height: 44)
                        }.disabled(draft.keys.count == 1).accessibilityLabel("Delete speed key")
                    }
                    HStack {
                        Text("\(draft.point.speed, specifier: "%.2f")×")
                            .monospacedDigit().frame(width: 66, alignment: .leading)
                        Slider(value: Binding(get: { log2(draft.point.speed) }, set: {
                            draft.change(speed: (exp2($0) * 100).rounded() / 100)
                        }), in: log2(0.05)...log2(20.0))
                        .accessibilityLabel("Key speed").accessibilityValue("\(draft.point.speed.formatted()) times")
                    }.frame(minHeight: 44)
                    Stepper {
                        Text("\(draft.point.time.seconds, specifier: "%.3f") s").monospacedDigit()
                    } onIncrement: {
                        draft.move(to: draft.point.time + draft.rate.frame)
                    } onDecrement: {
                        draft.move(to: draft.point.time - draft.rate.frame)
                    }.frame(minHeight: 44).accessibilityLabel("Key time in clip")
                    Menu {
                        ForEach(Easing.presets, id: \.self) { easing in
                            Button(easing.title) { draft.shape(easing) }
                        }
                    } label: {
                        LabeledContent("To next key", value: draft.point.easing.title).frame(minHeight: 44)
                    }.disabled(draft.index == draft.keys.count - 1)
                    HStack {
                        Button("At playhead") { insert(model.player.time - draft.clip.start) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .accessibilityLabel("Add key at playhead")
                        Button("At midpoint") { insert(draft.clip.duration.scaled(by: 0.5)) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .accessibilityLabel("Add key at midpoint")
                    }.buttonStyle(StudioButton())
                    Text(message ?? "Drag points to set speed and timing. Apply keeps the same pictures and moves later clips.")
                        .font(.caption).foregroundStyle(message == nil ? Color.secondary : Color.orange)
                }
                .padding(.vertical, 8)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(width: 314, height: 472)
    }

    private func insert(_ time: Time) {
        if time < .zero || time > draft.clip.duration {
            message = "Move the playhead inside the clip."
        } else {
            message = draft.add(at: time) ? nil : "A key here is already selected."
        }
    }
}

private struct SpeedRampPlot: View {
    @Binding var draft: SpeedRampDraft
    @GestureState private var dragging = false
    @State private var grabbed: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            let axes = RampAxes(size: proxy.size, duration: draft.clip.duration)
            Canvas { context, _ in
                for speed in [0.25, 1.0, 4.0] {
                    let y = axes.y(speed)
                    var guide = Path()
                    guide.move(to: CGPoint(x: axes.left, y: y))
                    guide.addLine(to: CGPoint(x: axes.right, y: y))
                    context.stroke(guide, with: .color(.white.opacity(speed == 1 ? 0.36 : 0.15)))
                    context.draw(Text("\(speed.formatted())×").font(.caption2).foregroundColor(.secondary),
                                 at: CGPoint(x: axes.left - 4, y: y), anchor: .trailing)
                }
                let curve = draft.curve
                var line = Path()
                for i in 0...128 {
                    let t = curve.duration.scaled(by: Double(i) / 128)
                    let p = axes.point(t, curve.speed(atClipTime: t))
                    if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                }
                context.stroke(line, with: .color(.cyan), lineWidth: 2)
                for (i, key) in draft.keys.enumerated() where key.time >= .zero && key.time <= curve.duration {
                    let p = axes.point(key.time, key.speed)
                    let box = CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)
                    context.fill(Path(ellipseIn: box), with: .color(i == draft.index ? .white : .cyan))
                }
            }
            .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    if grabbed == nil {
                        guard let nearest = axes.nearest(value.startLocation, keys: draft.keys) else { return }
                        draft.select(nearest)
                        grabbed = axes.point(draft.point.time, draft.point.speed)
                    }
                    guard let grabbed else { return }
                    let dx = value.translation.width, dy = value.translation.height
                    if abs(dx) >= 3 {
                        let fraction = min(1, max(0, (grabbed.x + dx - axes.left) / (axes.right - axes.left)))
                        draft.move(to: axes.duration.scaled(by: Double(fraction)))
                    }
                    if abs(dy) >= 3 {
                        let exponent = (0.5 - Double((grabbed.y + dy - 10) / axes.height)) * 2 * log2(20.0)
                        draft.change(speed: (exp2(min(5, max(-5, exponent))) * 100).rounded() / 100)
                    }
                }.onEnded { _ in grabbed = nil })
            .onChange(of: dragging) { _, active in if !active { grabbed = nil } }
            .accessibilityLabel("Speed curve")
        }.frame(height: 126)
    }
}

private struct RampAxes {
    let size: CGSize
    let duration: Time
    let left: CGFloat = 42
    var right: CGFloat { max(left + 1, size.width - 12) }
    var height: CGFloat { max(1, size.height - 20) }

    func y(_ speed: Double) -> CGFloat {
        10 + height * CGFloat(0.5 - log2(max(0.05, speed)) / (2 * log2(20.0)))
    }

    func point(_ time: Time, _ speed: Double) -> CGPoint {
        CGPoint(x: left + (right - left) * CGFloat(time.seconds / duration.seconds), y: y(speed))
    }

    func nearest(_ location: CGPoint, keys: [SpeedKey]) -> Int? {
        var result: Int?
        var best: CGFloat = 24
        for (i, key) in keys.enumerated() where key.time >= .zero && key.time <= duration {
            let p = point(key.time, key.speed)
            let distance = hypot(location.x - p.x, location.y - p.y)
            if distance < best { best = distance; result = i }
        }
        return result
    }
}
