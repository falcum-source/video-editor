import EditorCore
import SwiftUI
import UIKit

private extension MarkerColor {
    var tint: UIColor {
        switch self {
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        }
    }
}

final class MarkerRibbon: UIView {
    weak var model: EditorModel?
    private var buttons: [UIButton] = []
    private var visible: TimelineMarkerWindow?
    private let flags = MarkerFlags()

    func update(_ markers: [Marker], scale: TimelineScale, left: CGFloat) {
        if markers.isEmpty && visible == nil { return }
        let width = bounds.width
        if visible?.covers(markers, scale: scale, left: left, width: width) != true {
            let next = TimelineMarkerWindow(markers, scale: scale, left: left, width: width)
            if flags.superview == nil {
                clipsToBounds = true
                flags.isOpaque = false
                flags.isUserInteractionEnabled = false
                addSubview(flags)
            }
            flags.isHidden = next.groups.isEmpty
            flags.frame = CGRect(x: next.strip.origin - left, y: 0, width: next.strip.width, height: 44)
            flags.positions = next.groups.flatMap { group in
                group.map { (scale.x($0.time) - next.strip.origin, $0.color.tint) }
            }
            flags.setNeedsDisplay()
            while buttons.count < next.groups.count {
                let button = UIButton(type: .custom)
                addSubview(button)
                buttons.append(button)
            }
            for (index, button) in buttons.enumerated() {
                guard index < next.groups.count else {
                    if !button.isHidden {
                        button.isHidden = true
                        button.menu = nil
                        button.removeAction(identifiedBy: UIAction.Identifier(rawValue: "editMarker"), for: .touchUpInside)
                    }
                    continue
                }
                button.isHidden = false
                if let visible, visible.strip.rate == scale.rate, visible.groups.indices.contains(index),
                   visible.groups[index] == next.groups[index] { continue }
                configure(button, markers: next.groups[index], rate: scale.rate)
            }
            visible = markers.isEmpty ? nil : next
        }
        guard let visible else { return }
        flags.frame.origin.x = visible.strip.origin - left
        for index in visible.groups.indices {
            buttons[index].frame = visible.frame(index, scale: scale, left: left, width: width)
        }
    }

    private func configure(_ button: UIButton, markers: [Marker], rate: FrameRate) {
        guard let first = markers.first else { return }
        @Sendable func label(_ marker: Marker) -> String {
            let name = marker.name.isEmpty ? "Marker" : marker.name
            return "\(name), \(marker.color.rawValue), \(rate.timecode(marker.time))"
        }
        button.removeAction(identifiedBy: UIAction.Identifier(rawValue: "editMarker"), for: .touchUpInside)
        button.menu = nil
        button.accessibilityIdentifier = "timeline.marker.\(first.id)"
        button.showsMenuAsPrimaryAction = markers.count > 1
        if markers.count == 1 {
            button.accessibilityLabel = label(first)
            button.addAction(UIAction(identifier: UIAction.Identifier(rawValue: "editMarker")) { [weak self] _ in
                self?.edit(first)
            }, for: .touchUpInside)
        } else {
            button.accessibilityLabel = "\(markers.count) markers"
            // Dense beat maps can group thousands of markers. Build actions
            // only when a menu actually opens, never on the playback clock.
            let choices = UIDeferredMenuElement.uncached { [weak self] complete in
                complete(markers.enumerated().map { index, marker in
                    UIAction(title: "\(index + 1). \(label(marker))") { [weak self] _ in self?.edit(marker) }
                })
            }
            button.menu = UIMenu(children: [choices])
        }
    }

    private func edit(_ marker: Marker) {
        guard let model else { return }
        var host: UIResponder? = self
        while let current = host, !(current is UIViewController) { host = current.next }
        guard let parent = host as? UIViewController else { return }
        model.player.pause()
        let editor = UIHostingController(rootView: MarkerEditor(model: model, marker: marker))
        editor.overrideUserInterfaceStyle = .dark
        editor.sheetPresentationController?.detents = [.medium(), .large()]
        parent.present(editor, animated: true)
    }
}

private final class MarkerFlags: UIView {
    var positions: [(CGFloat, UIColor)] = []

    override func draw(_ rect: CGRect) {
        for (x, color) in positions {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x, y: 43))
            path.addLine(to: CGPoint(x: x - 7, y: 36))
            path.addLine(to: CGPoint(x: x - 7, y: 26))
            path.addLine(to: CGPoint(x: x + 7, y: 26))
            path.addLine(to: CGPoint(x: x + 7, y: 36))
            path.close()
            color.setFill()
            path.fill()
            UIColor.white.withAlphaComponent(0.7).setStroke()
            path.stroke()
        }
    }
}

private struct MarkerEditor: View {
    let model: EditorModel
    let marker: Marker
    @State private var name: String
    @State private var color: MarkerColor
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel, marker: Marker) {
        self.model = model
        self.marker = marker
        _name = State(initialValue: marker.name)
        _color = State(initialValue: marker.color)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(model.project.settings.frameRate.timecode(marker.time)) {
                    TextField("Marker name", text: $name)
                        .accessibilityLabel("Marker name")
                        .frame(minHeight: 44)
                    Picker("Colour", selection: $color) {
                        ForEach(MarkerColor.allCases, id: \.self) { option in
                            Label {
                                Text(option.rawValue.capitalized)
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(Color(uiColor: option.tint))
                            }
                            .tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("marker.colour")
                    .frame(minHeight: 44)
                }
                Button("Delete marker", role: .destructive) {
                    model.removeMarker(marker.id)
                    dismiss()
                }
                .frame(minHeight: 44)
            }
            .navigationTitle("Edit marker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.updateMarker(marker.id) {
                            $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            $0.color = color
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}
