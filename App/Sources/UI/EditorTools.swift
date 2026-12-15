import EditorCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditorTools: View {
    @ObservedObject var model: EditorModel
    let showsTitles: Bool
    let openVoiceOver: () -> Void

    @State private var showPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var stickersOnly = false
    @State private var showExport = false
    @State private var showTitle = false

    var body: some View {
        GeometryReader { area in
            ScrollView(.horizontal, showsIndicators: false) {
                // Reserve a full touch target for each tool, including voice-over.
                tools.frame(width: max(area.size.width, 8 * 44))
            }
        }
        .sheet(isPresented: $showTitle) {
            TitleInspector(model: model)
        }
    }

    private var tools: some View {
        HStack(spacing: 0) {
            Menu {
                Button("Photos", systemImage: "photo.on.rectangle") { showPhotos = true }
                Button("Stickers from Files", systemImage: "square.on.square.dashed") {
                    stickersOnly = true
                    showFiles = true
                }
                Button("Files", systemImage: "folder") { showFiles = true }
                Divider()
                PictureFitMenu(title: "Fit for new clips", fit: model.project.settings.defaultFit,
                               select: model.setDefaultFit)
            } label: {
                tool("Media", "plus.rectangle.on.rectangle")
            }
            .accessibilityLabel("Add media")
            .disabled(model.isImporting)

            Button {
                model.player.pause()
                showTitle = true
            } label: {
                tool("Title", "textformat")
            }
            .accessibilityLabel("Add title")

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

            Button {
                model.player.pause()
                openVoiceOver()
            } label: {
                tool("Voice", "mic.fill")
            }
            .accessibilityLabel("Voice-over")
            .accessibilityHint("Opens recording controls at the playhead.")
            .disabled(model.isImporting)

            Button {
                model.player.pause()
                showExport = true
            } label: {
                tool("Export", "square.and.arrow.up")
            }
            .accessibilityLabel("Export video")
            .disabled(model.project.isEmpty || model.isImporting)
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(!model.isOpen)
        .photosPicker(isPresented: $showPhotos, selection: $picked, selectionBehavior: .ordered,
                      matching: .any(of: [.videos, .images]), preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await model.importPicked(items) }
        }
        .onChange(of: showFiles) { _, visible in
            if !visible { stickersOnly = false }
        }
        .fileImporter(isPresented: $showFiles,
                      allowedContentTypes: stickersOnly ? [.gif, .webP, .png] : [.movie, .audio, .image, .gif, .webP],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await model.importFiles(urls) }
            case .failure(let error):
                model.message = error.localizedDescription
            }
        }
        .sheet(isPresented: $showExport) {
            ExportSheet(model: model, exporter: model.exporter)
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
}
