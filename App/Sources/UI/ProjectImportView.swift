import EditorCore
import SwiftUI
import UniformTypeIdentifiers

struct ProjectImportRequest: Identifiable {
    let id = UUID()
    var project: Project?
}

struct ProjectImportView: View {
    let model: EditorModel
    let open: (Project) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var reading = false
    @State private var source: URL?
    @State private var preview: ImportedProject?
    @State private var destination: EditorModel?
    @State private var problem: String?

    private static let types: [UTType] = [.xml, .folder, .package] +
        ImportFormat.fileExtensions.compactMap { UTType(filenameExtension: $0) }
    private static let rates: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60]

    init(model: EditorModel, resuming: Project?, open: @escaping (Project) -> Void) {
        self.model = model
        self.open = open
        _destination = State(initialValue: resuming.map { EditorModel(project: $0, store: model.store) })
    }

    var body: some View {
        NavigationStack {
            if let destination {
                RelinkMediaView(model: destination, originals: preview?.media ?? [], open: open)
            } else {
                Form {
                    if reading {
                        ProgressView("Reading project…")
                    } else if let preview {
                        review(preview)
                    } else {
                        Section("Export a timeline from your editor") {
                            LabeledContent("Final Cut Pro, LumaFusion or Resolve", value: "FCPXML")
                            LabeledContent("Premiere Pro or Resolve", value: "Final Cut Pro 7 XML")
                            LabeledContent("Edit decision list", value: "CMX 3600 EDL")
                        }
                        Text("Choose the exported file or an FCPXMLD package. You can locate the original footage after saving the project.")
                    }
                    Button { choosing = true } label: {
                        Label(preview == nil ? "Choose project file" : "Choose another file", systemImage: "folder")
                            .frame(minHeight: 44)
                    }
                    #if DEBUG
                    if preview == nil, ProcessInfo.processInfo.arguments.contains("-demo"),
                       ProcessInfo.processInfo.environment["DemoImportEDL"] != nil {
                        Button("Preview sample EDL") { read(nil) }.frame(minHeight: 44)
                    }
                    #endif
                }
                .disabled(reading)
                .navigationTitle("Import Project")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.frame(minHeight: 44).disabled(reading)
                    }
                }
                .interactiveDismissDisabled(reading)
                .fileImporter(isPresented: $choosing, allowedContentTypes: Self.types) { result in
                    switch result {
                    case .success(let url):
                        guard ImportFormat.fileExtensions.contains(url.pathExtension.lowercased()) else {
                            problem = "Choose an FCPXML, FCPXMLD, XML or EDL project."
                            return
                        }
                        read(url)
                    case .failure(let error):
                        problem = error.localizedDescription
                    }
                }
                .alert("Project import", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                    Button("OK") {}
                } message: { Text(problem ?? "") }
            }
        }
    }

    @ViewBuilder private func review(_ result: ImportedProject) -> some View {
        let project = result.project
        let rate = project.settings.frameRate
        Section(project.name) {
            LabeledContent("Format", value: result.format.title)
            LabeledContent("Duration", value: rate.timecode(project.duration))
            LabeledContent("Files to locate", value: "\(result.media.count)")
            if result.format == .edl {
                Picker("Frame rate", selection: Binding(get: { rate }, set: { read(source, rate: $0) })) {
                    ForEach(Self.rates, id: \.self) { value in
                        Text("\(value.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))) fps")
                            .tag(value)
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .accessibilityIdentifier("import.frameRate")
            }
        }
        if !result.warnings.isEmpty {
            Section("Import notes") {
                ForEach(result.warnings.indices, id: \.self) { index in
                    Label(result.warnings[index], systemImage: "exclamationmark.triangle")
                        .accessibilityLabel(result.warnings[index])
                }
            }
        }
        Button {
            do {
                try model.store.save(project)
                if project.unlinkedMedia.isEmpty {
                    open(project)
                } else {
                    destination = EditorModel(project: project, store: model.store)
                }
            } catch { problem = error.localizedDescription }
        } label: {
            Label("Save as new project", systemImage: "plus.rectangle").frame(minHeight: 44)
        }
    }

    private func read(_ url: URL?, rate: FrameRate? = nil) {
        guard !reading else { return }
        reading = true
        Task { @MainActor in
            defer { reading = false }
            do {
                if let url {
                    preview = try await model.previewProjectImport(from: url, frameRate: rate)
                } else {
                    #if DEBUG
                    if let sample = ProcessInfo.processInfo.environment["DemoImportEDL"] {
                        preview = try ProjectImporter.importProject(data: Data(sample.utf8), fileName: "Demo.edl", frameRate: rate)
                    }
                    #endif
                }
                source = url
            } catch let error as EditorCore.ImportError {
                switch error {
                case .unknownFormat: problem = "This file is not a supported timeline."
                case .unreadable(let reason): problem = "The timeline could not be read. \(reason)"
                case .noSequence: problem = "The file has no sequence to import."
                }
            } catch { problem = error.localizedDescription }
        }
    }
}

// NEEDS ENGINE: Read security-scoped files or a package's Info.fcpxml off the main thread,
// then call ProjectImporter.importProject. Keep folder access open through all matching relinks.
protocol ProjectFileAccess {
    @MainActor func previewProjectImport(from url: URL, frameRate: FrameRate?) async throws -> ImportedProject
    @MainActor func relinkMatchingFiles(in folder: URL, names: [UUID: String]) async throws -> [String]
}

extension EditorModel: ProjectFileAccess {}

extension ProjectFileAccess {
    func previewProjectImport(from url: URL, frameRate: FrameRate?) async throws -> ImportedProject {
        throw NSError(domain: "ProjectImport", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "This build cannot read project files yet."
        ])
    }

    func relinkMatchingFiles(in folder: URL, names: [UUID: String]) async throws -> [String] {
        throw NSError(domain: "ProjectImport", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Folder matching is not available in this build. Use Locate for each file."
        ])
    }
}
