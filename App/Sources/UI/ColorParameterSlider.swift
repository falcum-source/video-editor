import EditorCore
import SwiftUI

/// Keep unanimated controls compact. Once a curve exists, show the same navigation,
/// graph and easing menu used by motion and effect parameters.
struct ColorParameterSlider: View {
    let model: EditorModel
    let clip: Clip
    let parameter: ColorParameter
    let label: String
    let limits: ClosedRange<Double>
    var step: Double = 0.01
    let format: (Double) -> String
    @State private var editing = false

    var body: some View {
        let animated = clip.color.keyframes[parameter]?.isEmpty == false
        AnimatedReadout(clock: model.player.clock, rate: model.project.settings.frameRate,
                        clip: clip, animated: animated, followEdges: true) { frame in
            controls(at: frame, animated: animated)
        }
        .onChange(of: clip.id) { _, _ in finish() }
        .onDisappear { finish() }
    }

    private func controls(at frame: Time, animated: Bool) -> some View {
        let inside = (clip.start...clip.end).contains(frame)
        let source = clip.sourceTime(at: frame.clamped(clip.start, clip.end))
        let value = clip.color.value(of: parameter, at: source)
        let neutral = parameter.value(in: .identity)
        let reading = format(value)
        let controls = HStack(spacing: 0) {
            if !animated {
                Button {
                    guard model.selection == clip.id, !model.isDragging else { return }
                    model.player.pause()
                    _ = model.editorSetColorKeyframing(parameter, true)
                } label: {
                    Image(systemName: "diamond").foregroundStyle(Studio.sky)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Add \(label) keyframe")
                .disabled(!inside)
            }
            Button { write(neutral) } label: {
                Image(systemName: "arrow.counterclockwise")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Reset \(label)")
            .accessibilityHint(animated ? "Resets the value at the playhead only." : "")
            .disabled(value == neutral || (animated && !inside))
        }
        .buttonStyle(.plain)
        let header = HStack(spacing: 4) {
            Text(label)
            Spacer(minLength: 0)
            Text(reading).monospacedDigit().foregroundStyle(Studio.sky)
        }
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    header
                    controls
                }
                VStack(spacing: 0) {
                    header
                    controls
                }
            }
            Slider(value: Binding(get: { value }, set: write), in: limits, step: step) { active in
                if active {
                    guard model.selection == clip.id, !model.isDragging else { return }
                    model.player.pause()
                    editing = true
                    model.beginDrag()
                } else {
                    finish()
                }
            }
            .modifier(InspectorSliderRelease(finish: finish))
            .frame(minHeight: 44)
            .accessibilityLabel(label)
            .accessibilityValue(reading)
            .accessibilityHint(parameter == .vignetteAmount ? "Move left for darker edges or right for lighter edges." : "")
            .disabled(animated && !inside)
            if animated {
                KeyframeControls(model: model, player: model.player, clip: clip,
                                 track: .color(parameter), name: label)
            }
        }
    }

    private func write(_ value: Double) {
        guard model.selection == clip.id, editing || !model.isDragging else { return }
        if !editing { model.player.pause() }
        _ = model.editorSetColorValue(parameter, value)
    }

    private func finish() {
        guard editing else { return }
        editing = false
        model.endDrag("Adjust \(label)")
    }
}


/// Slider's editing callback starts the history transaction. If a scroll view or
/// an inspector refresh interrupts tracking, GestureState still resets on release
/// or cancellation. The owner only finishes an edit that it started.
struct InspectorSliderRelease: ViewModifier {
    let finish: () -> Void
    @GestureState private var tracking = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($tracking) { _, tracking, _ in tracking = true })
            .onChange(of: tracking) { _, active in
                if !active { finish() }
            }
    }
}
