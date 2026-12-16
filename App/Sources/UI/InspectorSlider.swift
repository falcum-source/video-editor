import SwiftUI
import UIKit

/// UISlider can send its first value before SwiftUI reports editing, and
/// rebuilding the inspector can interrupt that callback pair. Own the undo
/// group at the control that receives the value, release and cancel events.
struct InspectorSlider: UIViewRepresentable {
    let model: EditorModel
    let label: String
    let reading: String
    let value: Binding<Double>
    let limits: ClosedRange<Double>
    var step: Double?
    var action: String?
    var identifier: String?
    var pauseOnBegin = true

    /// Touch automation collects local samples and writes one edit on release.
    /// Its own session replaces the project drag and keeps playback running.
    struct Recording {
        let begin: () -> Void
        let finish: () -> Void
        let cancel: () -> Void
    }
    var recording: Recording?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISlider {
        let slider = Track()
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.begin), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.change(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.finish),
                         for: [.touchUpInside, .touchUpOutside])
        slider.addTarget(context.coordinator, action: #selector(Coordinator.cancel), for: .touchCancel)
        return slider
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISlider, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 120, height: 44)
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.control = self
        slider.isEnabled = context.environment.isEnabled
        (slider as? Track)?.increment = step.map { Float($0) }
        slider.accessibilityLabel = label
        slider.accessibilityIdentifier = identifier
        if !slider.isTracking {
            slider.minimumValue = Float(limits.lowerBound)
            slider.maximumValue = Float(limits.upperBound)
            slider.value = Float(value.wrappedValue)
        }
        slider.accessibilityValue = reading
    }

    static func dismantleUIView(_ uiView: UISlider, coordinator: Coordinator) {
        if coordinator.control.recording != nil { coordinator.cancel() }
        else { coordinator.finish() }
    }

    private final class Track: UISlider {
        var increment: Float?

        override func accessibilityIncrement() {
            guard let increment else { return super.accessibilityIncrement() }
            value = min(maximumValue, value + increment)
            sendActions(for: .valueChanged)
        }

        override func accessibilityDecrement() {
            guard let increment else { return super.accessibilityDecrement() }
            value = max(minimumValue, value - increment)
            sendActions(for: .valueChanged)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var control: InspectorSlider
        private var editing = false
        private var selection: UUID?

        init(_ control: InspectorSlider) { self.control = control }

        @objc func begin() {
            guard !editing, !control.model.isDragging else { return }
            if let recording = control.recording {
                recording.begin()
                editing = true
                return
            }
            if control.pauseOnBegin { control.model.player.pause() }
            selection = control.model.selection
            control.model.beginDrag()
            editing = true
        }

        @objc func change(_ slider: UISlider) {
            // Keyboard and VoiceOver changes can arrive without any touch.
            let discrete = !editing && !slider.isTracking
            begin()
            guard editing else { return }
            if control.recording == nil && (!control.model.isDragging || control.model.selection != selection) {
                finish()
                return
            }
            let limits = control.limits
            var updated = Double(slider.value)
            if let step = control.step, step > 0 {
                updated = limits.lowerBound + ((updated - limits.lowerBound) / step).rounded() * step
            }
            updated = min(max(updated, limits.lowerBound), limits.upperBound)
            slider.value = Float(updated)
            control.value.wrappedValue = updated
            if discrete { finish() }
        }

        @objc func cancel() {
            guard editing else { return }
            editing = false
            if let recording = control.recording { recording.cancel() }
            else { control.model.cancelDrag() }
        }

        @objc func finish() {
            guard editing else { return }
            editing = false
            if let recording = control.recording { recording.finish() }
            else { control.model.endDrag(control.action ?? control.label) }
        }
    }
}
