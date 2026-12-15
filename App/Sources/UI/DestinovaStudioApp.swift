import SwiftUI

@main
struct DestinovaStudioApp: App {
    @StateObject private var controlWindows = EffectWindowStore()

    var body: some Scene {
        WindowGroup {
            EditorRoot()
                .environmentObject(controlWindows)
                .preferredColorScheme(.dark)
                .tint(Studio.sky)
                .buttonBorderShape(.roundedRectangle(radius: 5))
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
    @State private var session: AppSession?
    @State private var archives = ArchiveInbox()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if let session {
                SessionContent(session: session)
            } else {
                ProgressView("Loading projects…")
            }
        }
        .environmentObject(archives)
        .safeAreaInset(edge: .top, spacing: 0) { ArchiveStatus(inbox: archives) }
        .onOpenURL { archives.receive($0) }
        .task {
            guard session == nil else { return }
            let arguments = ProcessInfo.processInfo.arguments
            let launched = await AppSession.launch(demo: arguments.contains("-demo"))
            if arguments.contains("-projects") { launched.closeProject() }
            session = launched
            archives.connect(launched)
        }
        .onChange(of: phase) { _, value in
            if value == .background { session?.appDidEnterBackground() }
        }
    }
}

private struct SessionContent: View {
    @ObservedObject var session: AppSession

    var body: some View {
        if let model = session.current {
            EditorView(model: model) {
                // Keep the editor open if saving failed so the user can try again.
                model.saveNow()
                if model.message == nil { session.closeProject() }
            }
            .id(model.project.id)
        } else {
            ProjectsView(session: session)
        }
    }
}
