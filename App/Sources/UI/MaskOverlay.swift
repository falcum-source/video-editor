import EditorCore
import SwiftUI
import UIKit

struct MaskOverlay: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine
    let maskID: UUID

    var body: some View {
        if let clip = model.selectedClip, !player.isPlaying,
           (clip.start..<clip.end).contains(player.time),
           let location = model.project.locate(clip.id),
           !model.project.tracks[location.track].locked, !model.project.tracks[location.track].hidden,
           let item = model.project.mediaItem(clip.mediaID),
           let mask = clip.masks.first(where: { $0.id == maskID }) {
            GeometryReader { proxy in
                let placement = MaskPlacement(preview: proxy.size, settings: model.project.settings,
                                              item: item, transform: clip.transform(at: player.time))
                let path = placement.outline(mask, at: clip.sourceTime(at: player.time))
                ZStack {
                    path.stroke(.black.opacity(0.7), lineWidth: 3)
                    path.stroke(.cyan, lineWidth: 1.5)
                    MaskPad(model: model, maskID: maskID, placement: placement)
                }
                .clipped()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Mask preview")
                .accessibilityHint("Adjust position, size and rotation in Effect Controls.")
                .accessibilityIdentifier("mask.preview")
            }
            .id(maskID)
        }
    }
}

// Shape rotation happens in the original picture. The clip then stretches and rotates that picture.
private struct MaskPlacement {
    let source: CGSize
    let placement: CGAffineTransform

    init(preview: CGSize, settings: ProjectSettings, item: MediaItem, transform: ClipTransform) {
        let project = CGSize(width: settings.width, height: settings.height)
        source = item.kind == .title || item.width <= 0 || item.height <= 0
            ? project : CGSize(width: item.width, height: item.height)
        let across = preview.width / source.width, down = preview.height / source.height
        let sx: CGFloat, sy: CGFloat
        switch transform.fit {
        case .fit: sx = min(across, down); sy = sx
        case .fill: sx = max(across, down); sy = sx
        case .stretch: sx = across; sy = down
        case .original: sx = preview.width / project.width; sy = sx
        }
        let x = preview.width * (0.5 + CGFloat(transform.x))
        let y = preview.height * (0.5 + CGFloat(transform.y))
        placement = CGAffineTransform(translationX: x, y: y)
            .rotated(by: CGFloat(transform.rotation) * .pi / 180)
            .scaledBy(x: sx * CGFloat(transform.scale), y: sy * CGFloat(transform.scale))
    }

    func outline(_ mask: EditorCore.Mask, at sourceTime: EditorCore.Time) -> Path {
        func value(_ p: MaskParameter) -> CGFloat { CGFloat(mask.value(p, at: sourceTime)) }
        let w = source.width * value(.width), h = source.height * value(.height)
        let bounds = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        let radius = value(.roundness) * min(w, h) / 2
        let path = mask.shape == .ellipse ? Path(ellipseIn: bounds) : Path(roundedRect: bounds, cornerRadius: radius)
        let shape = placement
            .translatedBy(x: value(.centerX) * source.width, y: value(.centerY) * source.height)
            .rotated(by: value(.rotation) * .pi / 180)
        return path.applying(shape)
    }

    // A drag is a vector, so the inverse needs only rotation and scale, never translation.
    func delta(_ drag: CGPoint) -> CGSize {
        let vector = CGSize(width: drag.x, height: drag.y).applying(placement.inverted())
        return CGSize(width: vector.width / source.width, height: vector.height / source.height)
    }
}

private struct MaskPad: UIViewRepresentable {
    let model: EditorModel
    let maskID: UUID
    let placement: MaskPlacement

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = true
        let target = context.coordinator
        let action = #selector(Coordinator.edit(_:))
        let gestures: [UIGestureRecognizer] = [
            UIPanGestureRecognizer(target: target, action: action),
            UIPinchGestureRecognizer(target: target, action: action),
            UIRotationGestureRecognizer(target: target, action: action)
        ]
        for gesture in gestures {
            gesture.delegate = target
            view.addGestureRecognizer(gesture)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.pad = self }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.cancel() }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var pad: MaskPad
        private var active = Set<ObjectIdentifier>()

        init(_ pad: MaskPad) { self.pad = pad }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            gestureRecognizer.view === other.view
        }

        func cancel() {
            guard !active.isEmpty else { return }
            active.removeAll()
            pad.model.cancelDrag()
        }

        // Pinching, twisting and moving at once should still take only one Undo.
        @objc func edit(_ gesture: UIGestureRecognizer) {
            let id = ObjectIdentifier(gesture)
            let model = pad.model
            switch gesture.state {
            case .began:
                if active.isEmpty {
                    guard !model.isDragging else { return }
                    model.beginDrag()
                }
                active.insert(id)
            case .changed, .ended:
                guard active.contains(id), model.isDragging else { return }
            default:
                if active.contains(id) { cancel() }
                return
            }
            guard let clip = model.selectedClip, let mask = clip.masks.first(where: { $0.id == pad.maskID }) else {
                cancel()
                return
            }
            let time = model.project.settings.frameRate.snap(model.player.time)
            let source = clip.sourceTime(at: time)
            func value(_ p: MaskParameter) -> Double { mask.value(p, at: source) }
            var edits: [(MaskParameter, Double)] = []
            if let pan = gesture as? UIPanGestureRecognizer {
                let delta = pad.placement.delta(pan.translation(in: pan.view))
                pan.setTranslation(.zero, in: pan.view)
                if delta.width != 0 { edits.append((.centerX, value(.centerX) + Double(delta.width))) }
                if delta.height != 0 { edits.append((.centerY, value(.centerY) + Double(delta.height))) }
            } else if let pinch = gesture as? UIPinchGestureRecognizer, pinch.scale != 1 {
                let factor = Double(pinch.scale)
                pinch.scale = 1
                edits = [(.width, value(.width) * factor), (.height, value(.height) * factor)]
            } else if let twist = gesture as? UIRotationGestureRecognizer, twist.rotation != 0 {
                edits = [(.rotation, value(.rotation) + Double(twist.rotation) * 180 / .pi)]
                twist.rotation = 0
            }
            if !edits.isEmpty {
                model.edit("Transform mask") { project in
                    for (parameter, updated) in edits {
                        try project.setMaskParameter(parameter, of: mask.id, in: clip.id, to: updated, at: time)
                    }
                }
            }
            if gesture.state == .ended {
                active.remove(id)
                if active.isEmpty { model.endDrag("Transform mask") }
            }
        }
    }
}
