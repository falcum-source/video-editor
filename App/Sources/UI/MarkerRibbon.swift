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
    private var groups: [[Marker]] = []
    private var positions: [(CGFloat, UIColor)] = []

    func update(_ markers: [Marker], scale: TimelineScale, left: CGFloat) {
        if markers.isEmpty && positions.isEmpty { return }
        // Markers are ordered. Only inspect the ones in this viewport.
        var lo = 0, hi = markers.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if scale.x(markers[mid].time) < left { lo = mid + 1 } else { hi = mid }
        }
        var centers: [CGFloat] = []
        var visible: [[Marker]] = []
        var previous: CGFloat?
        positions.removeAll(keepingCapacity: true)
        for marker in markers.dropFirst(lo) {
            let x = scale.x(marker.time) - left
            if x > bounds.width { break }
            positions.append((x, marker.color.tint))
            // Adjacent and simultaneous marks share a menu, keeping every one reachable.
            let center = max(22, min(x, bounds.width - 22))
            if let last = previous, center - last < 44 {
                visible[visible.count - 1].append(marker)
            } else {
                centers.append(center)
                visible.append([marker])
            }
            previous = center
        }
        while buttons.count < visible.count {
            let button = UIButton(type: .custom)
            addSubview(button)
            buttons.append(button)
        }
        for (index, button) in buttons.enumerated() {
            button.isHidden = index >= visible.count
            guard !button.isHidden else { continue }
            let start = centers[index] - 22
            let end = index + 1 < centers.count ? centers[index + 1] - 22 : bounds.width
            let last = visible[index].last.map { scale.x($0.time) - left } ?? centers[index]
            button.frame = CGRect(x: start, y: 0, width: max(44, min(end, last + 22) - start), height: 44)
            if !groups.indices.contains(index) || groups[index] != visible[index] {
                configure(button, markers: visible[index], rate: scale.rate)
            }
        }
        groups = visible
        setNeedsDisplay()
    }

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

    private func configure(_ button: UIButton, markers: [Marker], rate: FrameRate) {
        guard let first = markers.first else { return }
        func label(_ marker: Marker) -> String {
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
            button.menu = UIMenu(children: markers.enumerated().map { index, marker in
                UIAction(title: "\(index + 1). \(label(marker))") { [weak self] _ in self?.edit(marker) }
            })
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
