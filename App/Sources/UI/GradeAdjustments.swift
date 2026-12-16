import EditorCore
import SwiftUI

/// Each section resets independently, leaving curves, wheels and the clip's look intact.
struct GradeToneControls: View {
    let model: EditorModel
    @Binding var tone: ColorTone

    var body: some View {
        VStack(spacing: 3) {
            GradeSlider(model: model, label: "Highlights", value: $tone.highlights, limits: -1...1)
            GradeSlider(model: model, label: "Shadows", value: $tone.shadows, limits: -1...1)
            GradeSlider(model: model, label: "Whites", value: $tone.whites, limits: -1...1)
            GradeSlider(model: model, label: "Blacks", value: $tone.blacks, limits: -1...1)
            Button("Reset tone") { tone = .identity }
                .frame(minHeight: 44).disabled(tone == .identity)
        }
    }
}

struct GradeCreativeControls: View {
    let model: EditorModel
    @Binding var creative: CreativeLook

    var body: some View {
        VStack(spacing: 3) {
            GradeSlider(model: model, label: "Vibrance", value: $creative.vibrance, limits: -1...1)
            GradeSlider(model: model, label: "Faded film", value: $creative.fadedFilm)
            GradeSlider(model: model, label: "Sharpen", value: $creative.sharpen, limits: -1...1)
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
            Button("Reset creative") { creative = .identity }
                .frame(minHeight: 44).disabled(creative == .identity)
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

struct GradeVignetteControls: View {
    let model: EditorModel
    @Binding var vignette: GradeVignette

    var body: some View {
        VStack(spacing: 3) {
            GradeSlider(model: model, label: "Vignette amount", value: $vignette.amount, limits: -1...1)
                .accessibilityHint("Move left for darker edges or right for lighter edges.")
            GradeSlider(model: model, label: "Midpoint", value: $vignette.midpoint)
            GradeSlider(model: model, label: "Roundness", value: $vignette.roundness, limits: -1...1)
            GradeSlider(model: model, label: "Feather", value: $vignette.feather)
            Button("Reset vignette") { vignette = .none }
                .frame(minHeight: 44).disabled(vignette == .none)
        }
    }
}
