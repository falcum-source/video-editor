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

    @Environment(\.scenePhase) private var phase
    @State private var image: CGImage?
    @State private var session: TemplatePreviewRenderer?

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
            .task(id: phase == .active ? request : nil) {
                guard phase == .active, !Task.isCancelled else { return }
                // Only gallery artwork is shared. Keep custom words and the settings
                // replay queue local to this presentation, even with multiple windows.
                let renderer: TemplatePreviewRenderer
                if cropped {
                    renderer = .gallery
                } else if let session {
                    renderer = session
                } else {
                    renderer = TemplatePreviewRenderer()
                    session = renderer
                }
                let next = await renderer.image(for: request)
                guard !Task.isCancelled else { return }
                image = next
            }
            .onDisappear {
                session = nil
                image = nil
            }
    }
}
