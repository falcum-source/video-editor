import EditorCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditorTools: View {
    @ObservedObject var model: EditorModel
    let showsTitles: Bool
    let docked: Bool
    let openVoiceOver: () -> Void

    @State private var showPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var stickersOnly = false
    @State private var showExport = false
    @State private var showTitle = false
    @State private var showTemplates = false

    var body: some View {
        GeometryReader { area in
            ScrollView(.horizontal, showsIndicators: false) {
                // Reserve a full touch target for each tool, including voice-over.
                tools(wide: area.size.width >= 740, inline: area.size.width >= 980)
                    .frame(minWidth: area.size.width, minHeight: area.size.height)
            }
        }
        .background(Studio.card)
        .overlay(alignment: .top) { Divider() }
        .sheet(isPresented: $showTitle) {
            TitleInspector(model: model)
        }
    }

    private func tools(wide: Bool, inline: Bool) -> some View {
        HStack(spacing: 0) {
            Menu {
                Button("Photos", systemImage: "photo.on.rectangle") { showPhotos = true }
                Button("Stickers from Files", systemImage: "square.on.square.dashed") {
                    stickersOnly = true
                    showFiles = true
                }
                Button("Files", systemImage: "folder") { showFiles = true }
                Button("Graphic templates", systemImage: "rectangle.3.group") {
                    model.player.pause()
                    showTemplates = true
                }
                Divider()
                PictureFitMenu(title: "Fit for new clips", fit: model.project.settings.defaultFit,
                               select: model.setDefaultFit)
            } label: {
                tool("Media", "plus.rectangle.on.rectangle", wide: wide)
            }
            .accessibilityLabel("Add media")
            .disabled(model.isImporting)
            .sheet(isPresented: $showTemplates) {
                GraphicTemplateBrowser(model: model)
            }

            Button {
                model.player.pause()
                showTitle = true
            } label: {
                tool("Title", "textformat", wide: wide)
            }
            .accessibilityLabel("Add title")

            if !docked { AutoCaptionButton(model: model, showsLabel: wide) }
            Button(action: model.splitAtPlayhead) { tool("Split", "rectangle.split.2x1", wide: wide) }
                .accessibilityLabel("Split at playhead")
                .accessibilityHint("Divides the clip in two and keeps both parts.")
                .disabled(model.project.isEmpty)

            ClipEditMenu(model: model, inline: inline, wide: wide, showsTitles: showsTitles)

            Group {
                Button { model.deleteSelection() } label: { tool("Delete", "trash", wide: wide) }
                    .accessibilityLabel("Delete selected clip")
                Button { model.deleteSelection(ripple: true) } label: {
                    tool("Ripple", "arrow.left.and.right", wide: wide)
                }
                .accessibilityLabel("Ripple delete")
                .accessibilityHint("Deletes the clip and closes the gap on its track.")
            }
            .disabled(model.selectedClip == nil)

            Menu {
                Button("Video track", systemImage: "film") { model.addTrack(.video) }
                Button("Audio track", systemImage: "waveform") { model.addTrack(.audio) }
            } label: {
                tool("Track", "rectangle.stack.badge.plus", wide: wide)
            }
            .accessibilityLabel("Add track")

            Button {
                model.player.pause()
                openVoiceOver()
            } label: {
                tool("Voice", "mic.fill", wide: wide)
            }
            .accessibilityLabel("Voice-over")
            .accessibilityHint("Opens recording controls at the playhead.")
            .disabled(model.isImporting)

            if wide { Spacer(minLength: 0) }
            Button {
                model.player.pause()
                showExport = true
            } label: {
                tool("Export", "square.and.arrow.up", wide: wide)
            }
            .foregroundStyle(Studio.sky)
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

    private func tool(_ title: String, _ symbol: String, wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 3))
        return layout {
            Image(systemName: symbol).font(.system(size: wide ? 14 : 16, weight: .medium))
            if showsTitles {
                Text(title).font(wide ? .caption : .caption2).lineLimit(1)
            }
        }
        .padding(.horizontal, wide ? 10 : 2)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}
