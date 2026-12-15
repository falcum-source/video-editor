import EditorCore
import SwiftUI

struct PictureFitMenu: View {
    let title: String
    let fit: FitMode
    let select: (FitMode) -> Void

    var body: some View {
        Menu {
            ForEach(FitMode.allCases, id: \.self) { mode in
                Button {
                    if mode != fit { select(mode) }
                } label: {
                    if mode == fit {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
            }
        } label: {
            LabeledContent(title, value: fit.title)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(fit.title)
    }
}

struct PictureLayoutButton: View {
    let model: EditorModel
    let clip: Clip
    @State private var showing = false

    var body: some View {
        Button {
            model.player.pause()
            showing = true
        } label: {
            Label("Picture layouts", systemImage: "rectangle.split.2x1")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton())
        .disabled(model.isDragging)
        .popover(isPresented: $showing) {
            PictureLayoutPanel(model: model, clip: clip, analysis: model.analysis)
                .frame(idealWidth: 350, idealHeight: 470)
                .presentationDetents([.height(470), .large])
                .presentationCompactAdaptation(.sheet)
        }
    }
}
