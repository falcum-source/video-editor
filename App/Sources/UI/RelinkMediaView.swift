import EditorCore
import SwiftUI
import UniformTypeIdentifiers

struct RelinkMediaView: View {
    @ObservedObject var model: EditorModel
    let originals: [ImportedMedia]
    let open: (Project) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var locating: UUID?
    @State private var choosing = false
    @State private var busy = false
    @State private var notes: [String] = []
    @State private var problem: String?

    var body: some View {
        let missing = model.unlinkedMedia
        let paths = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, $0) })
        List {
            Section {
                if busy {
                    ProgressView("Linking footage…")
                } else if missing.isEmpty {
                    Label("All media linked", systemImage: "checkmark.circle.fill")
                } else {
                    Button {
                        locating = nil
                        choosing = true
                    } label: {
                        Label("Find all in folder", systemImage: "folder").frame(minHeight: 44)
                    }
                }
            } header: {
                Text(model.project.name)
            } footer: {
                if !missing.isEmpty {
                    Text("Choose the originals to copy into the project. You can return later from the project’s options menu.")
                }
            }
            if !notes.isEmpty {
                Section("Relink notes") {
                    ForEach(notes.indices, id: \.self) { Text(notes[$0]) }
                }
            }
            if !missing.isEmpty {
                Section("Missing files (\(missing.count))") {
                    ForEach(missing) { file in
                        let original = paths[file.id]
                        let name = original?.originalFileName ?? file.name
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(name).font(.headline)
                                if let path = original?.originalPath, !path.isEmpty {
                                    Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                locating = file.id
                                choosing = true
                            } label: {
                                Text("Locate").frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Locate \(name)")
                        }
                    }
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Relink media")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Projects") { finish { dismiss() } }
                    .frame(minHeight: 44).disabled(busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Open project") { finish { open(model.project) } }
                    .frame(minHeight: 44).disabled(busy)
            }
        }
        .interactiveDismissDisabled()
        .fileImporter(isPresented: $choosing, allowedContentTypes: locating == nil ? [.folder] : [.movie, .audio, .image]) { result in
            switch result {
            case .success(let url):
                relink(url, id: locating, paths: paths)
            case .failure(let error):
                problem = error.localizedDescription
            }
        }
        .alert("Relink media", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    private func finish(_ onSave: () -> Void) {
        model.close()
        if let message = model.message {
            problem = message
            model.message = nil
        } else {
            onSave()
        }
    }

    private func relink(_ url: URL, id: UUID?, paths: [UUID: ImportedMedia]) {
        busy = true
        Task { @MainActor in
            defer {
                busy = false
                if let message = model.message {
                    problem = message
                    model.message = nil
                }
            }
            if let id {
                if let changes = await model.relink(mediaID: id, to: url) {
                    notes.append(contentsOf: changes)
                } else if model.message == nil {
                    problem = "This item could not be linked."
                }
                return
            }
            let names = Dictionary(uniqueKeysWithValues: model.unlinkedMedia.map {
                ($0.id, paths[$0.id]?.originalFileName ?? $0.name)
            })
            do {
                let changes = try await model.relinkMatchingFiles(in: url, names: names)
                let count = names.count - model.unlinkedMedia.count
                notes.append("Linked \(count) of \(names.count) files.")
                notes.append(contentsOf: changes)
            } catch { problem = error.localizedDescription }
        }
    }
}
