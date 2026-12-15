import EditorCore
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

extension EditorModel {
    // NEEDS ENGINE: Open the sample project for -demo, otherwise resume the latest project or create one.
    @MainActor static func initialEditor(demo: Bool) async -> EditorModel {
        EditorModel(project: Project(name: demo ? "Demo" : "Untitled"))
    }

    // NEEDS ENGINE: Provide a video-only SwiftUI surface connected to this model's player.
    @MainActor var editorPreview: some View {
        Label("Preview unavailable", systemImage: "video.slash")
            .foregroundStyle(.secondary)
    }
}
