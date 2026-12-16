import EditorCore
import SwiftUI

/// The same controls serve one effect and its matching instances on
/// multiple clips. Changing the visible group never edits the project.
struct EffectParameterList: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let effect: Effect
    var shared: SharedEffect? = nil
    @State private var section = RadiantGlowSection.light
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let radiant = effect.kind == .radiantGlow
        if radiant {
            Divider()
            sections
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .disabled(model.isDragging)
            Text(section.hint)
                .font(.caption2)
                .foregroundStyle(Studio.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
        }
        ForEach(radiant ? section.parameters : effect.kind.parameters, id: \.key) { parameter in
            Divider()
            EffectParameterSlider(model: model, player: model.player, clip: clip,
                                  effect: effect, parameter: parameter, shared: shared)
        }
    }

    private func keyed(_ group: RadiantGlowSection) -> Bool {
        group.parameters.contains {
            effect.parameters[$0.key]?.isAnimated == true || shared?.animatedClip($0.key) != nil
        }
    }

    private var sections: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 1) {
                    ForEach(RadiantGlowSection.allCases, id: \.self) { group in
                        let selected = section == group
                        let animated = keyed(group)
                        Button { section = group } label: {
                            Text(group.rawValue)
                                .fixedSize()
                                .padding(.horizontal, 4)
                                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                                .foregroundStyle(selected ? Studio.sky : Color.primary)
                                .background(Studio.card)
                                .overlay(alignment: .bottom) {
                                    if selected { Rectangle().fill(Studio.sky).frame(height: 2) }
                                }
                                .overlay(alignment: .topTrailing) {
                                    if animated {
                                        Image(systemName: "diamond.fill").font(.system(size: 7))
                                            .foregroundStyle(Studio.gold).padding(3).accessibilityHidden(true)
                                    }
                                }
                        }
                        .accessibilityIdentifier("effect.radiantGlow.section." + group.rawValue.lowercased())
                        .accessibilityValue(animated ? "Has keyframes" : "")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            Menu {
                ForEach(RadiantGlowSection.allCases, id: \.self) { group in
                    Button { section = group } label: {
                        if section == group { Label(group.rawValue, systemImage: "checkmark") }
                        else if keyed(group) { Label(group.rawValue, systemImage: "diamond.fill") }
                        else { Text(group.rawValue) }
                    }
                    .accessibilityIdentifier("effect.radiantGlow.section." + group.rawValue.lowercased())
                    .accessibilityValue(keyed(group) ? "Has keyframes" : "")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(section.rawValue).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 11))
                }
                .foregroundStyle(Studio.sky)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .background(Studio.card)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Radiant glow controls")
            .accessibilityValue(section.rawValue)
            .accessibilityIdentifier("effect.radiantGlow.sections")
        }
    }
}
