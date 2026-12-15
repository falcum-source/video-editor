import EditorCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditorTools: View {
    @ObservedObject var model: EditorModel
    let showsTitles: Bool

    @State private var showPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var exporting = false
    @State private var movie: URL?

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                Button("Photos", systemImage: "photo.on.rectangle") { showPhotos = true }
                Button("Files", systemImage: "folder") { showFiles = true }
            } label: {
                tool("Media", "plus.rectangle.on.rectangle")
            }
            .accessibilityLabel("Add media")
            .disabled(model.isImporting)

            Button(action: model.splitAtPlayhead) { tool("Split", "scissors") }
                .accessibilityLabel("Split at playhead")
                .disabled(model.project.isEmpty)

            Group {
                Button { model.deleteSelection() } label: { tool("Delete", "trash") }
                    .accessibilityLabel("Delete selected clip")
                Button { model.deleteSelection(ripple: true) } label: {
                    tool("Ripple", "arrow.left.and.right")
                }
                .accessibilityLabel("Ripple delete")
                .accessibilityHint("Deletes the clip and closes the gap on its track.")
            }
            .disabled(model.selectedClip == nil)

            Menu {
                Button("Video track", systemImage: "film") { model.addTrack(.video) }
                Button("Audio track", systemImage: "waveform") { model.addTrack(.audio) }
            } label: {
                tool("Track", "rectangle.stack.badge.plus")
            }
            .accessibilityLabel("Add track")

            Button(action: export) {
                tool("Export", "square.and.arrow.up")
            }
            .accessibilityLabel("Export video")
            .disabled(model.project.isEmpty || model.isImporting)
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(!model.isOpen || exporting)
        .photosPicker(isPresented: $showPhotos, selection: $picked, selectionBehavior: .ordered,
                      matching: .any(of: [.videos, .images]))
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await model.importPicked(items) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .audio, .image],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await model.importFiles(urls) }
            case .failure(let error):
                model.message = error.localizedDescription
            }
        }
        .sheet(isPresented: Binding(get: { movie != nil }, set: { if !$0 { movie = nil } })) {
            if let movie {
                ShareLink(item: movie) {
                    Label("Share or save video", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .presentationDetents([.height(160)])
            }
        }
        .overlay {
            if exporting {
                HStack {
                    ProgressView()
                    Text("Exporting video…")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial)
            }
        }
    }

    private func tool(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
            if showsTitles {
                Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            }
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: showsTitles ? 56 : 44)
        .contentShape(Rectangle())
    }

    private func export() {
        exporting = true
        Task { @MainActor in
            defer { exporting = false }
            do { movie = try await model.export() }
            catch { model.message = error.localizedDescription }
        }
    }
}
