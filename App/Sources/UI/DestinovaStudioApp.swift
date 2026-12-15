import EditorCore
import SwiftUI

@main
struct DestinovaStudioApp: App {
    @StateObject private var controlWindows = EffectWindowStore()

    var body: some Scene {
        WindowGroup {
            EditorRoot()
                .environmentObject(controlWindows)
                .preferredColorScheme(.dark)
        }
        WindowGroup("Effect Controls", for: UUID.self) { id in
            EffectControlsWindow(id: id.wrappedValue, store: controlWindows)
                .preferredColorScheme(.dark)
                .tint(Color(red: 0.49, green: 0.75, blue: 1))
                .buttonBorderShape(.roundedRectangle(radius: 5))
        }
    }
}

private struct EditorRoot: View {
    @State private var model: EditorModel?
    @State private var browsing = true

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
                ProgressView("Loading projects…")
            }
        }
        .task {
            guard model == nil else { return }
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-demo") {
                browsing = arguments.contains("-projects")
                model = await EditorModel.initialEditor(demo: true)
            } else {
                // A library with no projects should stay empty until the user creates one.
                model = EditorModel(project: Project(name: "Untitled"))
            }
        }
    }
}
