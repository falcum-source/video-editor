import EditorCore
import SwiftUI

struct ProjectBinBrowser<Grid: View>: View {
    @ObservedObject var model: EditorModel
    @ViewBuilder let grid: () -> Grid
    @State private var multicam = false
    @State private var search = false
    @State private var newBin = false
    @State private var name = ""
    @State private var browsing = false
    @State private var folder: UUID?
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        VStack(spacing: 0) {
            if browsing {
                let bin = folder.flatMap { model.panel.bin($0) }
                let smart = folder.flatMap { model.panel.smartBin($0) }
                let current = bin?.id ?? smart?.id
                HStack(spacing: 0) {
                    Button {
                        folder = bin?.parent ?? smart?.parent
                        if current == nil { browsing = false }
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(current == nil ? "Back to project media" : "Back to parent bin")
                    Text(bin?.name ?? smart?.name ?? "Bins")
                        .font(.footnote.weight(.semibold))
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button { search = true } label: {
                        Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                    }.accessibilityLabel("Find project media")
                    if smart == nil {
                        Button { name = ""; newBin = true } label: {
                            Image(systemName: "folder.badge.plus").frame(width: 44, height: 44)
                        }.accessibilityLabel("New bin")
                    }
                }
                BinList(model: model, folder: current) { folder = $0 }
                    .id(current)
            } else {
                let shots = model.panel.subclips.count
                let summary = shots == 1 ? "1 subclip" : "\(shots) subclips"
                HStack(spacing: 0) {
                    Button { browsing = true } label: {
                        HStack(spacing: 6) {
                            Label("Bins", systemImage: "folder")
                            Spacer(minLength: 0)
                            if shots > 0 {
                                ViewThatFits(in: .horizontal) {
                                    Text(summary).fixedSize()
                                    Text("\(shots)")
                                }
                                .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption2.bold())
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(sky)
                    .accessibilityLabel("Bins")
                    .accessibilityValue(summary)
                    Button {
                        model.player.pause()
                        multicam = true
                    } label: {
                        Image(systemName: "rectangle.split.2x2").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Create multicam")
                    .disabled(!model.isOpen || model.isDragging)
                    .sheet(isPresented: $multicam) {
                        MulticamSetup(model: model, progress: model.audioAnalysis)
                            .presentationDetents([.height(430), .large])
                    }
                }
                grid()
            }
        }
        .tint(sky)
        .alert("New bin", isPresented: $newBin) {
            TextField("Bin name", text: $name)
            Button("Create") { if let id = model.addBin(name: name, in: folder) { folder = id } }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $search) {
            MediaSearch(model: model, folder: folder) { id in folder = id }
                .presentationDetents([.medium, .large])
        }
    }
}

// One listing per folder, including saved searches. Usage counts can span all timelines,
// so build the list from an immutable snapshot away from the editor's main thread.
private struct BinPage: Sendable {
    let bins: [Bin]
    let smart: [SmartBin]
    let items: [PanelItem]
    let media: [UUID: MediaItem]

    init(project: Project, folder: UUID?) {
        if let folder, project.panel.smartBin(folder) != nil {
            bins = []
            smart = []
            items = project.smartBinItems(folder)
        } else {
            let contents = project.binContents(folder)
            bins = contents.bins
            smart = contents.smartBins
            items = contents.items
        }
        media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

private struct BinList: View {
    @ObservedObject var model: EditorModel
    let folder: UUID?
    let open: (UUID) -> Void
    @State private var page: BinPage?
    @State private var editing: PanelItem?
    @State private var renameID: UUID?
    @State private var rename = ""
    @State private var removing: UUID?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if let page {
                    ForEach(page.bins) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.fill")
                    }
                    ForEach(page.smart) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.badge.gearshape")
                    }
                    ForEach(page.items) { item in
                        if let source = page.media[item.mediaID] {
                            HStack(spacing: 0) {
                                row(item, source: source)
                                Button { editing = item } label: {
                                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                                }.accessibilityLabel("Manage " + item.name)
                            }
                        }
                    }
                    if page.bins.isEmpty && page.smart.isEmpty && page.items.isEmpty {
                        Text("No items in this bin").font(.footnote).foregroundStyle(.secondary).padding(.vertical)
                    }
                } else {
                    ProgressView("Opening bin…").font(.footnote)
                }
            }
            .padding(.horizontal, 6)
        }
        .disabled(!model.isOpen || model.isDragging)
        .sheet(item: $editing) { item in
            MediaInspector(model: model, item: item).presentationDetents([.medium, .large])
        }
        .alert("Rename bin", isPresented: Binding(get: { renameID != nil },
            set: { if !$0 { renameID = nil } }), presenting: renameID) { id in
            TextField("Name", text: $rename)
            Button("Save") { model.renamePanelItem(id, to: rename) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove bin?", isPresented: Binding(get: { removing != nil },
            set: { if !$0 { removing = nil } }), presenting: removing) { id in
            Button("Remove bin", role: .destructive) { model.removeBin(id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Media stays in the project. Contents move up one level.") }
        .task(id: model.isDragging ? nil : model.rootProject) {
            guard !model.isDragging else { return }
            let project = model.rootProject
            let result = await Task.detached(priority: .userInitiated) { [folder] in
                BinPage(project: project, folder: folder)
            }.value
            guard !Task.isCancelled else { return }
            page = result
        }
    }

    private func folderButton(_ name: String, id: UUID, symbol: String) -> some View {
        Button { open(id) } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.tint)
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open bin \(name)")
        .contextMenu {
            Button("Rename", systemImage: "pencil") { rename = name; renameID = id }
            BinDestinationMenu(model: model, id: id)
            Button("Remove bin", systemImage: "trash", role: .destructive) { removing = id }
        }
    }

    private func row(_ item: PanelItem, source: MediaItem) -> some View {
        let kind = item.isSubclip ? "Subclip" : item.category.title
        let duration = model.rootProject.settings.frameRate.timecode(item.duration)
        return Button {
            guard !model.isDragging else { return }
            if source.isEmptySequence {
                model.player.pause()
                model.openSequence(source.id)
            } else {
                model.placeItem(item.id)
            }
        } label: {
            HStack(spacing: 6) {
                BinThumbnail(model: model, source: source, range: item.sourceRange)
                    .id(item.sourceRange)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 3) {
                        if let label = item.label {
                            let rgb = label.rgb
                            Circle().fill(Color(red: rgb.red, green: rgb.green, blue: rgb.blue)).frame(width: 7, height: 7)
                        }
                        if item.flag == .favorite { Image(systemName: "heart.fill").foregroundStyle(.pink) }
                        if item.flag == .reject { Image(systemName: "xmark.circle").foregroundStyle(.orange) }
                        Text(item.name).font(.caption.weight(.medium)).truncationMode(.middle)
                    }
                    ViewThatFits(in: .horizontal) {
                        if item.duration > .zero {
                            Text("\(kind) · \(duration)").fixedSize()
                            Text(duration).fixedSize()
                        }
                        Text(kind)
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(item.isSubclip ? Color.mint : Color.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Image(systemName: source.isEmptySequence ? "arrow.up.right.square" : "plus").foregroundStyle(.tint).font(.caption)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Color(red: 0.137, green: 0.153, blue: 0.196), in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(source.isEmptySequence ? "Open \(item.name)" : "Add \(item.name) at playhead")
        .disabled(source.isEmptySequence && !model.canManageSequences)
        .accessibilityValue(item.duration > .zero ? "\(kind), \(duration)" : kind)
        .disabled(item.isSubclip && item.sourceRange == nil)
    }
}

struct BinThumbnail: View {
    let model: EditorModel
    let source: MediaItem
    let range: EditorCore.TimeRange?
    @State private var thumbnail: UIImage?

    var body: some View {
        Color.black
            .frame(width: 44, height: 30)
            .overlay {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFit()
                } else {
                    Image(systemName: source.kind == .audio ? "waveform" : "film")
                        .foregroundStyle(.tint)
                }
            }
            .clipShape(.rect(cornerRadius: 3))
            .task(id: model.isOpen) {
                guard model.isOpen, thumbnail == nil, source.kind == .video || source.kind == .image else { return }
                let middle = range.map { $0.start + $0.duration.scaled(by: 0.5) } ?? .zero
                model.timelineThumbnail(for: source, at: middle) { thumbnail = $0 }
            }
    }
}
