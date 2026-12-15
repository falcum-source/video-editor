import SwiftUI

@main
struct DestinovaStudioApp: App {
    var body: some Scene {
        WindowGroup {
            EditorRoot()
                .preferredColorScheme(.dark)
        }
    }
}

private struct EditorRoot: View {
    @State private var model: EditorModel?

    var body: some View {
        Group {
            if let model {
                EditorView(model: model)
            } else {
                ProgressView("Opening editor…")
            }
        }
        .task {
            guard model == nil else { return }
            model = await EditorModel.initialEditor(demo: ProcessInfo.processInfo.arguments.contains("-demo"))
        }
    }
}
