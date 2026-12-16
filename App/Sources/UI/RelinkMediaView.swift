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
    @State private var busy = true
    @State private var missing: [MediaItem] = []
    @State private var checked = false
    @State private var pendingChanges: [String] = []
    @State private var decision: CheckedContinuation<Bool, Never>?
    @State private var reviewing = false
    @State private var linking: Task<Void, Never>?
    @State private var notes: [String] = []
    @State private var problem: String?

    var body: some View {
        let paths = Dictionary(originals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        List {
            Section {
                if busy {
                    ProgressView(missing.isEmpty ? "Checking project media…" : "Linking footage…")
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
                                if !file.fileName.isEmpty {
                                    Label("Project copy missing", systemImage: "externaldrive.badge.exclamationmark")
                                        .font(.caption).foregroundStyle(.orange)
                                    Text(file.fileName).font(.caption).foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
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
        .modifier(ProjectSaveConflict(model: model, busy: busy) {
            _ = try await model.saveRecoveryCopy()
            model.release()
            dismiss()
        })
        .task {
            guard !checked else { return }
            missing = await model.missingMediaFiles()
            checked = true
            busy = false
        }
        .onDisappear {
            linking?.cancel()
            answer(false)
        }
        .alert("Change clips to fit this file?", isPresented: $reviewing) {
            Button("Link and change clips", role: .destructive) { answer(true) }
            Button("Cancel", role: .cancel) { answer(false) }
        } message: {
            Text(pendingChanges.joined(separator: "\n"))
        }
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

    private func answer(_ accepted: Bool) {
        decision?.resume(returning: accepted)
        decision = nil
    }

    private func finish(_ onSave: () -> Void) {
        model.close()
        if let message = model.message {
            problem = message
            model.message = nil
        } else if model.saveConflict == nil {
            model.release()
            onSave()
        }
    }

    private func relink(_ url: URL, id: UUID?, paths: [UUID: ImportedMedia]) {
        busy = true
        linking = Task { @MainActor in
            defer {
                linking = nil
                busy = false
                if let message = model.message {
                    problem = message
                    model.message = nil
                }
            }
            if let id {
                let changes = await model.relink(mediaID: id, to: url, confirmChanges: { warnings in
                    guard !Task.isCancelled else { return false }
                    return await withCheckedContinuation { reply in
                        pendingChanges = warnings
                        decision = reply
                        reviewing = true
                    }
                })
                if let changes {
                    notes.append(contentsOf: changes)
                    missing.removeAll { $0.id == id }
                }
                return
            }
            let names = Dictionary(missing.map {
                ($0.id, paths[$0.id]?.originalFileName ?? $0.name)
            }, uniquingKeysWith: { first, _ in first })
            do {
                let changes = try await model.relinkMatchingFiles(in: url, names: names,
                                                                  originals: paths.mapValues(\.originalFileName))
                missing = await model.missingMediaFiles()
                let count = Set(names.keys).subtracting(missing.map(\.id)).count
                notes.append("Linked \(count) of \(names.count) files.")
                notes.append(contentsOf: changes)
            } catch { problem = error.localizedDescription }
        }
    }
}
