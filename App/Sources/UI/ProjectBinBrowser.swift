import EditorCore
import SwiftUI

/// A compact browser owns both its inline field and the sheets it presents.
/// Changing its parent layout while the keyboard opens tears down the sheet.
struct ProjectInputActive: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct ProjectBinBrowser<Grid: View>: View {
    @ObservedObject var model: EditorModel
    var leadingInset: CGFloat = 0
    @Binding var finding: Bool
    @ViewBuilder let grid: () -> Grid
    @SceneStorage("project.media.list") private var listMode = false
    @State private var multicam = false
    @State private var search = false
    @State private var query = ""
    @FocusState private var typing: Bool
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
                let title = bin?.name ?? smart?.name ?? "Bins"
                HStack(spacing: 0) {
                    Button {
                        folder = bin?.parent ?? smart?.parent
                        if current == nil { browsing = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                            Text(title)
                                .font(.caption.weight(.semibold))
                                .truncationMode(.middle)
                                .lineLimit(1)
                        }
                        .padding(.leading, 5)
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(current == nil ? "Back to project media" : "Back to parent bin")
                    .accessibilityValue(title)
                    .help(title)
                    Button { search = true } label: {
                        Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                    }.accessibilityLabel("Find project media")
                    if smart == nil {
                        Button { name = ""; newBin = true } label: {
                            Image(systemName: "folder.badge.plus").frame(width: 44, height: 44)
                        }.accessibilityLabel("New bin")
                    }
                }
                .padding(.leading, leadingInset)
                BinList(model: model, folder: current) { folder = $0 }
                    .id(current)
            } else {
                Group {
                    if finding { searchTools }
                    else { projectTools }
                }
                .padding(.leading, leadingInset)
                Divider()
                if finding {
                    BinList(model: model, folder: nil, allMedia: true, query: query) { _ in }
                } else if model.project.media.isEmpty {
                    ScrollView {
                        ProjectFilesButton(model: model)
                            .frame(maxWidth: 216)
                            .padding(.horizontal, 6)
                    }
                } else if listMode {
                    BinList(model: model, folder: nil, allMedia: true) { _ in }
                } else {
                    grid()
                }
            }
        }
        .tint(sky)
        .transformPreference(ProjectInputActive.self) { active in
            active = active || finding || search || newBin || multicam
        }
        .sheet(isPresented: $multicam) {
            MulticamSetup(model: model, progress: model.audioAnalysis)
                .presentationDetents([.height(430), .large])
        }
        .alert("New bin", isPresented: $newBin) {
            TextField("Bin name", text: $name)
            Button("Create") { if let id = model.addBin(name: name, in: folder) { folder = id } }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $search) {
            MediaSearch(model: model, folder: browsing ? folder : nil, initialText: finding ? query : nil) { id in
                endSearch()
                folder = id
                browsing = true
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var projectTools: some View {
        let shots = model.panel.subclips.count
        let summary = shots == 1 ? "1 subclip" : "\(shots) subclips"
        let viewTitle = listMode ? "Show media grid" : "Show media list"
        let symbol = listMode ? "square.grid.2x2" : "list.bullet"
        return GeometryReader { area in
            HStack(spacing: 0) {
                Button { browsing = true } label: {
                    ViewThatFits {
                        if shots > 0 {
                            Label("Bins · " + summary, systemImage: "folder").fixedSize()
                        }
                        Label("Bins", systemImage: "folder").fixedSize()
                        Image(systemName: "folder").font(.system(size: 16))
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Bins")
                .accessibilityValue(summary)
                if area.size.width >= 220 && !model.project.media.isEmpty {
                    ProjectFilesButton(model: model, compact: true)
                }
                Button { finding = true } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Find project media")
                .help("Find project media")
                if area.size.width >= 176 {
                    Button { listMode.toggle() } label: {
                        Image(systemName: symbol).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(viewTitle)
                    .help(viewTitle)
                    Button(action: openMulticam) {
                        Image(systemName: "rectangle.split.2x2").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Create multicam")
                    .disabled(!model.isOpen || model.isDragging)
                } else {
                    Menu {
                        Button(viewTitle, systemImage: symbol) { listMode.toggle() }
                        Button("Create multicam", systemImage: "rectangle.split.2x2", action: openMulticam)
                            .disabled(!model.isOpen || model.isDragging)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Project media options")
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(sky)
        }
        .frame(height: 44)
    }

    private func endSearch() {
        typing = false
        finding = false
        query = ""
    }

    private func advancedSearch() {
        typing = false
        search = true
    }

    private var searchTools: some View {
        GeometryReader { area in
            HStack(spacing: 0) {
                TextField("Find", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($typing)
                    .onSubmit { typing = false }
                    .onKeyPress(.escape) { endSearch(); return .handled }
                    .accessibilityLabel("Find by name, notes or codec")
                    .accessibilityIdentifier("project.search")
                    .font(.callout)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.black.opacity(0.28))
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { typing = true })
                if area.size.width >= 228 {
                    Button {
                        query = ""
                        typing = true
                    } label: {
                        Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                    }
                    .disabled(query.isEmpty)
                    .accessibilityLabel("Clear search")
                    Button(action: advancedSearch) {
                        Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Filters and sort")
                    .help("Filters and sort")
                } else {
                    Menu {
                        if area.size.width < 176 {
                            Button("Close search", systemImage: "xmark", action: endSearch)
                        }
                        Button("Filters and sort", systemImage: "slider.horizontal.3", action: advancedSearch)
                        Button("Clear search", systemImage: "delete.left") {
                            query = ""
                            typing = true
                        }.disabled(query.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel("Search options")
                    .help("Search options")
                }
                if area.size.width >= 176 {
                    Button(action: endSearch) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close search")
                    .help("Close search")
                }
            }
            .font(.system(size: 16))
            .accessibilityAction(.escape) { endSearch() }
        }
        .frame(height: 44)
        .onAppear { typing = true }
    }

    private func openMulticam() {
        model.player.pause()
        multicam = true
    }
}

// One listing per folder, including saved searches. Usage counts can span all timelines,
// so build the list from an immutable snapshot away from the editor's main thread.
private struct BinPage: Sendable {
    let project: Project
    let bins: [Bin]
    let smart: [SmartBin]
    let items: [PanelItem]
    let media: [UUID: MediaItem]

    let searchIndex: ProjectMediaIndex?
    let query: String?

    init(project: Project, folder: UUID?, allMedia: Bool, query: String?, previous: ProjectMediaIndex?) {
        self.project = project
        self.query = query
        let index = query.map { _ in
            if let previous, previous.project == project { return previous }
            return ProjectMediaIndex(project)
        }
        searchIndex = index
        if let query, let index {
            bins = []
            smart = []
            items = index.results(matching: MediaFilter(text: query), sortedBy: MediaSort())
        } else if allMedia {
            // Same sources and import order as the grid, including filed media.
            bins = []
            smart = []
            items = project.panelItems().filter { !$0.isSubclip }
        } else if let folder, project.panel.smartBin(folder) != nil {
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
    var allMedia = false
    var query: String?
    private struct Request: Equatable {
        let project: Project
        let query: String?
    }
    let open: (UUID) -> Void
    @State private var page: BinPage?
    @State private var editing: PanelItem?
    @State private var renameID: UUID?
    @State private var rename = ""
    @State private var removing: UUID?

    var body: some View {
        GeometryReader { area in
            listing(width: area.size.width)
        }
    }

    private func listing(width: CGFloat) -> some View {
        let showThumbnail = width >= 240
        // Preserve a full add/drag target next to Source and Manage at 132 pt.
        let margin = min(6, max(0, (width - 132) / 2))
        return ScrollView {
            LazyVStack(spacing: 0) {
                if let page, page.query == query {
                    ForEach(page.bins) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.fill")
                    }
                    ForEach(page.smart) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.badge.gearshape")
                    }
                    ForEach(page.items) { item in
                        if let source = page.media[item.mediaID] {
                            HStack(spacing: 0) {
                                row(item, source: source, showThumbnail: showThumbnail)
                                SourceOpenButton(id: item.id, media: source, name: item.name)
                                Button { editing = item } label: {
                                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                                }.accessibilityLabel("Manage " + item.name)
                            }
                            .overlay(alignment: .bottom) { Divider() }
                        }
                    }
                    if page.bins.isEmpty && page.smart.isEmpty && page.items.isEmpty {
                        Text(query != nil ? "No matching media" : allMedia ? "No project media" : "No items in this bin")
                            .font(.footnote).foregroundStyle(.secondary).padding(.vertical)
                    }
                } else {
                    ProgressView(query == nil ? "Opening bin…" : "Searching…").font(.footnote)
                }
            }
            .padding(.horizontal, margin)
        }
        .scrollDismissesKeyboard(.immediately)
        .disabled(!model.isOpen || model.isDragging || page?.project != model.rootProject)
        .preference(key: ProjectInputActive.self, value: editing != nil || renameID != nil)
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
        .task(id: model.isDragging ? nil : Request(project: model.rootProject, query: query)) {
            guard !model.isDragging else { return }
            let project = model.rootProject
            if page?.project == project && page?.query == query { return }
            if query?.isEmpty == false {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            let previous = page?.searchIndex
            let result = await Task.detached(priority: .userInitiated) { [folder, allMedia, query] in
                BinPage(project: project, folder: folder, allMedia: allMedia, query: query, previous: previous)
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
            .background(Color.white.opacity(0.045))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open bin \(name)")
        .contextMenu {
            Button("Rename", systemImage: "pencil") { rename = name; renameID = id }
            BinDestinationMenu(model: model, id: id)
            Button("Remove bin", systemImage: "trash", role: .destructive) { removing = id }
        }
    }

    private func row(_ item: PanelItem, source: MediaItem, showThumbnail: Bool) -> some View {
        let kind = item.isSubclip ? "Subclip" : item.category.title
        let duration = model.rootProject.settings.frameRate.timecode(item.duration)
        let usage = item.usageCount == 0 ? "Unused" : item.usageCount == 1 ? "1 use" : "\(item.usageCount) uses"
        let details = [item.duration > .zero ? "\(kind), \(duration)" : kind, usage, item.label?.title,
                       item.flag == .none ? nil : item.flag.title].compactMap { $0 }.joined(separator: ", ")
        return Button {
            guard !model.isDragging else { return }
            if source.isEmptySequence {
                model.player.pause()
                model.openSequence(source.id)
            } else if allMedia && !item.isSubclip {
                model.place(item.id)
            } else {
                model.placeItem(item.id)
            }
        } label: {
            HStack(spacing: 6) {
                if showThumbnail {
                    BinThumbnail(model: model, source: source, range: item.sourceRange)
                        .id(item.sourceRange)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 3) {
                        if let label = item.label {
                            let rgb = label.rgb
                            Circle().fill(Color(red: rgb.red, green: rgb.green, blue: rgb.blue)).frame(width: 7, height: 7)
                        }
                        if item.flag == .favorite { Image(systemName: "heart.fill").foregroundStyle(.pink) }
                        if item.flag == .reject { Image(systemName: "xmark.circle").foregroundStyle(.orange) }
                        Text(item.name).font(.caption.weight(.medium))
                            .lineLimit(showThumbnail ? 1 : 2).truncationMode(.middle)
                    }
                    ViewThatFits(in: .horizontal) {
                        if item.duration > .zero {
                            Text("\(kind) · \(duration) · \(usage)").fixedSize()
                            Text("\(duration) · \(usage)").fixedSize()
                        }
                        Text("\(kind) · \(usage)").fixedSize()
                        Text(usage)
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(item.isSubclip ? Color.mint : Color.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                if showThumbnail {
                    Image(systemName: source.isEmptySequence ? "arrow.up.right.square" : "plus")
                        .foregroundStyle(.tint).font(.caption)
                }
            }
            .padding(.horizontal, showThumbnail ? 6 : 1)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(source.isEmptySequence ? "Open \(item.name)" : "Add \(item.name) at playhead")
        .disabled(source.isEmptySequence && !model.canManageSequences)
        .accessibilityValue(details)
        .help(item.name + " · " + details)
        .disabled(item.isSubclip && item.sourceRange == nil)
        .modifier(ProjectItemDrag(model: model, itemID: item.id, source: source))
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
            .task(id: model.isOpen) {
                guard model.isOpen, thumbnail == nil, source.kind == .video || source.kind == .image else { return }
                let middle = range.map { $0.start + $0.duration.scaled(by: 0.5) } ?? .zero
                model.timelineThumbnail(for: source, at: middle) { thumbnail = $0 }
            }
    }
}
