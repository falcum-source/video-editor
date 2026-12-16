import EditorCore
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
        coordinator.dismantle()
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
        private struct Session {
            let model: EditorModel
            let token: Int?
            let selection: UUID?
            let frame: EditorCore.Time?
            let label: String
            let identifier: String?
            let action: String
            let recording: Recording?
        }
        private var session: Session?
        private var interrupted = false

        init(_ control: InspectorSlider) { self.control = control }

        @objc func begin() { acquire(touch: true) }

        private func acquire(touch: Bool) {
            guard session == nil, !interrupted else { return }
            guard !control.model.isDragging else {
                // The other control might release before this finger moves.
                interrupted = touch
                return
            }
            if let recording = control.recording {
                recording.begin()
            } else {
                if control.pauseOnBegin { control.model.player.pause() }
                control.model.beginDrag()
            }
            let pinFrame = control.recording == nil && control.pauseOnBegin
            let frame = pinFrame ? control.model.project.settings.frameRate.snap(control.model.player.time) : nil
            session = Session(model: control.model, token: control.model.activeDragToken,
                              selection: control.model.selection, frame: frame, label: control.label,
                              identifier: control.identifier, action: control.action ?? control.label,
                              recording: control.recording)
        }

        @objc func change(_ slider: UISlider) {
            // Keyboard and VoiceOver changes can arrive without any touch.
            let discrete = session == nil && !slider.isTracking
            acquire(touch: !discrete)
            // Keep a refused or interrupted touch inert until release. A
            // new playhead frame must not acquire another unintended key.
            guard !interrupted, let session, accepts(session) else {
                if !discrete { interrupted = true }
                slider.value = Float(control.value.wrappedValue)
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

        private func accepts(_ session: Session) -> Bool {
            guard session.model === control.model, session.label == control.label,
                  session.identifier == control.identifier else { return false }
            if session.recording != nil { return control.recording != nil }
            guard control.recording == nil, let token = session.token, control.model.activeDragToken == token,
                  control.model.selection == session.selection else { return false }
            guard let frame = session.frame else { return true }
            return frame == control.model.project.settings.frameRate.snap(control.model.player.time)
        }

        @objc func cancel() { end(cancelled: true) }
        @objc func finish() { end(cancelled: false) }
        func dismantle() { end(cancelled: session?.recording != nil) }

        private func end(cancelled: Bool) {
            let wasInterrupted = interrupted
            interrupted = false
            guard let session else { return }
            self.session = nil
            let cancel = cancelled || session.model !== control.model
            if let recording = session.recording {
                if cancel || wasInterrupted || !accepts(session) { recording.cancel() }
                else { recording.finish() }
            } else if let token = session.token, session.model.activeDragToken == token {
                if cancel { session.model.cancelDrag() }
                else { session.model.endDrag(session.action) }
            }
        }
    }
}
