import EditorCore
import SwiftUI

/// Animated sections use the same source-time controls as basic correction.
/// The split tints are static and remain part of the creative section.
struct GradeAdjustmentControls: View {
    let model: EditorModel
    let clip: Clip
    let section: GradeSection
    @Binding var creative: CreativeLook

    private var canReset: Bool {
        if clip.color.keyframes.contains(where: { $0.key.gradeSection == section && !$0.value.isEmpty }) { return true }
        switch section {
        case .tone: return clip.color.grade.tone != .identity
        case .creative: return clip.color.grade.creative != .identity
        case .vignette: return clip.color.grade.vignette != .none
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            ForEach(ColorParameter.allCases.filter { $0.gradeSection == section }, id: \.self) { parameter in
                ColorParameterSlider(model: model, clip: clip, parameter: parameter,
                                     label: parameter.title, limits: parameter.range) {
                    $0.formatted(.percent)
                }
            }
            if section == .creative {
                DisclosureGroup {
                    tint("Shadow", hue: $creative.shadowTintHue, amount: $creative.shadowTintAmount)
                    tint("Highlight", hue: $creative.highlightTintHue, amount: $creative.highlightTintAmount)
                    GradeSlider(model: model, label: "Tint balance", value: $creative.tintBalance, limits: -1...1)
                } label: {
                    HStack(spacing: 6) {
                        Text("Split tint")
                        swatch(creative.shadowTintHue, creative.shadowTintAmount)
                        swatch(creative.highlightTintHue, creative.highlightTintAmount)
                    }
                    .frame(minHeight: 44)
                }
            }
            Button("Reset \(section.rawValue)") {
                guard model.selection == clip.id, !model.isDragging else { return }
                model.player.pause()
                model.resetGradeSection(section)
            }
            .frame(minHeight: 44)
            .disabled(!canReset)
            .accessibilityHint("Removes adjustments and keyframes in this section only.")
        }
    }

    private func swatch(_ hue: Double, _ amount: Double) -> some View {
        Circle().fill(Color(hue: hue / 360, saturation: amount, brightness: 0.9))
            .frame(width: 13, height: 13).accessibilityHidden(true)
    }

    private func tint(_ name: String, hue: Binding<Double>, amount: Binding<Double>) -> some View {
        VStack(spacing: 3) {
            GradeSlider(model: model, label: "\(name) tint amount", value: amount)
            GradeSlider(model: model, label: "\(name) tint hue", value: hue, limits: 0...359, degrees: true)
                .tint(Color(hue: hue.wrappedValue / 360, saturation: 0.7, brightness: 1))
        }
    }
}
