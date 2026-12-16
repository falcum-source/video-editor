import EditorCore
import SwiftUI

/// Gallery cards show the painted area at the midpoint. Only settings supply a moving clock.
struct TemplateSample: View {
    let model: EditorModel
    let template: GraphicTemplate
    let options: TemplateOptions
    var duration: EditorCore.Time?
    var cropped = true
    var progress: Double = 0.5

    @State private var image: CGImage?

    var body: some View {
        let request = TemplatePreviewRequest(template: template, options: options, settings: model.project.settings,
                                             duration: duration, cropped: cropped, progress: progress)
        LinearGradient(colors: [.indigo.opacity(0.55), .black, .teal.opacity(0.32)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(cropped ? 0.84 : 1)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: request) {
                let next = await TemplatePreviewRenderer.shared.image(for: request)
                guard !Task.isCancelled else { return }
                image = next
            }
    }
}
