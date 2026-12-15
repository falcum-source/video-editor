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
    @State private var browsing = false

    var body: some View {
        Group {
            if let model {
                if browsing {
                    ProjectsView(model: model) { project in
                        if project != model.project {
                            self.model = EditorModel(project: project, store: model.store)
                        }
                        browsing = false
                    }
                } else {
                    EditorView(model: model) {
                        model.close()
                        if model.message == nil { browsing = true }
                    }
                }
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
