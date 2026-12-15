import EditorCore
import SwiftUI

struct RotoscopeInspector: View {
    let model: EditorModel
    let clip: Clip
    @State private var sliding = false

    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        VStack(spacing: 4) {
            if let effect = clip.effects.first(where: { $0.kind == .removeBackground }) {
                Toggle("Subject cutout", isOn: Binding(
                    get: { effect.enabled },
                    set: { enabled in
                        guard model.selection == clip.id, !model.isDragging else { return }
                        model.edit("Toggle cutout") { try $0.setEffectEnabled(effect.id, in: clip.id, enabled) }
                    }
                ))
                .frame(minHeight: 44)
                .fontWeight(.semibold)
                choice("subject", title: "Subject", effect: effect)
                choice("background", title: "Background", effect: effect)
                if let feather = effect.kind.parameter("feather"), effect.parameters["feather"]?.isAnimated == false {
                    let amount = effect.value("feather", at: .zero)
                    let label = amount.formatted(.number.precision(.fractionLength(0...1))) + " px"
                    LabeledContent(feather.title, value: label)
                    Slider(value: Binding(get: { amount }, set: { set("feather", to: $0, on: effect) }),
                           in: feather.range, onEditingChanged: edit)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Cutout edge feather")
                        .accessibilityValue(label)
                        .onDisappear { edit(false) }
                } else {
                    LabeledContent("Edge feather", value: "Keyframed")
                        .foregroundStyle(.secondary)
                }
                if ["subject", "background", "feather"].contains(where: { effect.parameters[$0]?.isAnimated == true }) {
                    Text("Edit keyframed settings in the Remove background effect.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Isolate subject").fontWeight(.semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    addButton("People", people: true)
                    addButton("Any subject", people: false)
                }
            }
        }
        .buttonStyle(.plain)
        .font(.footnote)
        .tint(sky)
        .padding(8)
        .background(Color(red: 0.137, green: 0.153, blue: 0.196), in: .rect(cornerRadius: 6))
    }

    private func addButton(_ title: String, people: Bool) -> some View {
        Button {
            guard model.selection == clip.id, !model.isDragging else { return }
            model.player.pause()
            model.edit("Isolate subject") { project in
                guard project.clip(clip.id)?.effects.contains(where: { $0.kind == .removeBackground }) == false else { return }
                let effect = try project.addEffect(.removeBackground, to: clip.id)
                try project.setEffectParameter("subject", of: effect.id, in: clip.id, to: people ? 0 : 1, at: nil)
            }
        } label: {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(sky)
                .background(sky.opacity(0.13), in: .rect(cornerRadius: 5))
        }
        .accessibilityLabel(people ? "Isolate people" : "Isolate any subject")
        .accessibilityIdentifier(people ? "roto.addPeople" : "roto.addAny")
    }

    @ViewBuilder
    private func choice(_ key: String, title: String, effect: Effect) -> some View {
        if let options = effect.kind.options(key) {
            let animated = effect.parameters[key]?.isAnimated == true
            let current = Int(effect.value(key, at: .zero).rounded())
            let label = animated ? "Keyframed" : (options.indices.contains(current) ? options[current] : "Choose")
            Menu {
                ForEach(options.indices, id: \.self) { index in
                    Button { set(key, to: Double(index), on: effect) } label: {
                        if index == current { Label(options[index], systemImage: "checkmark") }
                        else { Text(options[index]) }
                    }
                }
            } label: {
                HStack {
                    Text(title)
                    Spacer(minLength: 0)
                    Text(label).foregroundStyle(sky)
                    Image(systemName: animated ? "diamond.fill" : "chevron.down")
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(animated)
            .accessibilityLabel("Cutout \(title)")
            .accessibilityValue(label)
            .accessibilityIdentifier("roto.\(key)")
        }
    }

    private func set(_ key: String, to value: Double, on effect: Effect) {
        guard model.selection == clip.id, !model.isDragging || sliding,
              effect.parameters[key]?.isAnimated == false else { return }
        // A nil time also protects a parameter animated in another inspector since this view drew.
        model.edit("Change cutout") {
            try $0.setEffectParameter(key, of: effect.id, in: clip.id, to: value, at: nil)
        }
    }

    private func edit(_ active: Bool) {
        guard sliding != active, !active || !model.isDragging else { return }
        sliding = active
        if active {
            model.player.pause()
            model.beginDrag()
        } else {
            model.endDrag("Feather cutout")
        }
    }
}
