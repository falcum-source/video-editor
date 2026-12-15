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
