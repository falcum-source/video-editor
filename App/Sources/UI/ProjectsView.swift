import EditorCore
import SwiftUI

struct ProjectsView: View {
    @ObservedObject var model: EditorModel
    let open: (Project) -> Void
    @State private var projects: [Project] = []
    @State private var creating = false
    @State private var importRequest: ProjectImportRequest?
    @State private var renaming: Project?
    @State private var deleting: Project?
    @State private var name = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 320), spacing: 14)], spacing: 16) {
                    ForEach(projects) { project in
                        card(project)
                    }
                }
                .padding()
            }
            .overlay {
                if projects.isEmpty {
                    ContentUnavailableView("No projects", systemImage: "film",
                                           description: Text("Use New Project to start editing."))
                }
            }
            .navigationTitle("Projects")
            .toolbar {
                Button { importRequest = ProjectImportRequest() } label: {
                    Label("Import Project", systemImage: "square.and.arrow.down").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Import Project")
                Button { creating = true } label: {
                    Label("New Project", systemImage: "plus").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("New Project")
            }
        }
        .onReceive(model.store.$projects) { projects = $0 }
        .sheet(item: $importRequest) { request in
            ProjectImportView(model: model, resuming: request.project) { project in
                importRequest = nil
                open(project)
            }
        }
        .sheet(isPresented: $creating) {
            NewProjectView { name, settings in
                let project = try model.store.create(name: name, settings: settings)
                creating = false
                open(project)
            }
        }
        .alert("Rename project", isPresented: presented($renaming), presenting: renaming) { project in
            TextField("Project name", text: $name)
            Button("Rename") {
                do { try model.store.rename(project.id, to: name) }
                catch { problem = error.localizedDescription }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete project?", isPresented: presented($deleting), presenting: deleting) { project in
            Button("Delete", role: .destructive) {
                model.store.delete(project.id)
                if model.store.projects.contains(where: { $0.id == project.id }) {
                    problem = "Couldn't delete this project."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            Text("“\(project.name)” and its imported copies of your media will be permanently deleted.")
        }
        .alert("Projects", isPresented: presented($problem)) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func card(_ project: Project) -> some View {
        let settings = project.settings
        let duration = settings.frameRate.timecode(project.duration)
        return VStack(spacing: 0) {
            Button { open(project) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    ZStack {
                        Color.black.opacity(0.55)
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.accentColor, lineWidth: 2)
                            .aspectRatio(CGFloat(settings.width) / CGFloat(max(1, settings.height)), contentMode: .fit)
                            .padding(22)
                    }
                    .frame(height: 110)
                    .overlay(alignment: .bottomTrailing) {
                        Text(duration).font(.caption.monospacedDigit()).padding(5).background(.black.opacity(0.75))
                    }
                    Text(project.name).font(.headline).lineLimit(1).padding(.horizontal, 10)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(project.name)")
            .accessibilityValue(duration)
            HStack {
                Text("\(settings.width) × \(settings.height)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Menu {
                    if !project.unlinkedMedia.isEmpty {
                        Button("Relink media", systemImage: "link") {
                            importRequest = ProjectImportRequest(project: project)
                        }
                    }
                    Button("Rename", systemImage: "pencil") {
                        name = project.name
                        renaming = project
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = project }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Options for \(project.name)")
            }
            .padding(.leading, 10)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
        .clipShape(.rect(cornerRadius: 12))
    }
}
