import EditorCore
import SwiftUI
import UniformTypeIdentifiers

struct GradeCubeExport: View {
    let model: EditorModel
    let clip: Clip
    @State private var preparing: Task<Void, Never>?
    @State private var document: CubeDocument?
    @State private var saving = false
    @State private var title = ""

    var body: some View {
        Button(action: export) {
            HStack {
                if preparing != nil {
                    ProgressView().controlSize(.small)
                    Text("Preparing look…")
                } else {
                    Label("Export .cube…", systemImage: "square.and.arrow.up")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Studio.sky)
        .disabled(preparing != nil || model.isDragging)
        .accessibilityIdentifier("grade.exportCube")
        .accessibilityLabel(preparing == nil ? "Export cube LUT" : "Preparing look")
        .accessibilityHint("Save the colour at the playhead as a 33-point LUT in Files.")
        .fileExporter(isPresented: $saving, document: document, contentType: CubeDocument.type,
                      defaultFilename: title) { result in
            document = nil
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                model.message = error.localizedDescription
            }
        }
        .onDisappear { preparing?.cancel() }
        if includesSpatialEffects {
            Text("A LUT excludes vignette, sharpening and HSL key blur.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var includesSpatialEffects: Bool {
        let grade = clip.color.grade.active
        let off = clip.color.grade.off
        let keys = clip.color.keyframes
        return !grade.vignette.isIdentity || grade.creative.sharpen != 0
            || grade.secondaries.contains(where: { $0.blur > 0 })
            || (!off.contains(.creative) && keys[.sharpen] != nil)
            || (!off.contains(.vignette) && keys[.vignetteAmount] != nil)
    }

    @MainActor private func export() {
        guard preparing == nil, !model.isDragging, model.selection == clip.id,
              let current = model.project.clip(clip.id) else { return }
        model.player.pause()
        let time = model.player.time
        guard current.range.contains(time) || time == current.end else {
            model.message = "Move the playhead onto the selected clip to export its colour."
            return
        }
        let name = model.project.mediaItem(current.mediaID)?.name ?? model.project.name
        let snapshot = GradeCube(clip: current, playhead: time, name: name)
        preparing = Task { @MainActor in
            defer { preparing = nil }
            do {
                let data = try await snapshot.data()
                guard !Task.isCancelled, !model.isGone else { return }
                title = CubeDocument.type.preferredFilenameExtension == "cube" ? snapshot.title : snapshot.title + ".cube"
                document = CubeDocument(data: data)
                saving = true
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, !model.isGone else { return }
                model.message = error.localizedDescription
            }
        }
    }
}

private struct CubeDocument: FileDocument {
    static let type: UTType = {
        guard let type = UTType(filenameExtension: "cube", conformingTo: .data), !type.isDynamic else { return .data }
        return type
    }()
    static var readableContentTypes: [UTType] { [type] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
