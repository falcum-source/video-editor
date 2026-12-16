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
    @State private var options = ProjectListOptions()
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
                BinList(model: model, folder: current, options: .constant(ProjectListOptions())) { folder = $0 }
                    .id(current)
            } else {
                Group {
                    if finding { searchTools }
                    else { projectTools }
                }
                .padding(.leading, leadingInset)
                Divider()
                if finding || (listMode && !model.project.media.isEmpty) {
                    BinList(model: model, folder: nil, allMedia: true,
                            query: finding ? query : nil, options: $options) { _ in }
                } else if model.project.media.isEmpty {
                    ScrollView {
                        ProjectFilesButton(model: model)
                            .frame(maxWidth: 216)
                            .padding(.horizontal, 6)
                    }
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
            MediaSearch(model: model, folder: browsing ? folder : nil, initialText: finding ? query : nil,
                        initialOptions: options) { id in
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
                if listMode && area.size.width >= 264 {
                    listMenu()
                }
                if area.size.width >= 220 && !model.project.media.isEmpty {
                    ProjectFilesButton(model: model, compact: true)
                }
                Button { finding = true } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Find project media")
                .help("Find project media")
                if area.size.width >= 176 {
                    Button { switchView() } label: {
                        Image(systemName: symbol).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(viewTitle)
                    .help(viewTitle)
                    if listMode && area.size.width < 264 {
                        listMenu(multicam: true)
                    } else {
                        Button(action: openMulticam) {
                            Image(systemName: "rectangle.split.2x2").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Create multicam")
                        .disabled(!model.isOpen || model.isDragging)
                    }
                } else {
                    Menu {
                        if listMode { Menu("Sort and filter list") { optionsContent } }
                        Button(viewTitle, systemImage: symbol) { switchView() }
                        Button("Create multicam", systemImage: "rectangle.split.2x2", action: openMulticam)
                            .disabled(!model.isOpen || model.isDragging)
                    } label: {
                        Image(systemName: options.filtered ? "line.3.horizontal.decrease.circle.fill" : "ellipsis")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Project media options")
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(sky)
        }
        .frame(height: 44)
    }

    private func switchView() {
        listMode.toggle()
        if !listMode { options = ProjectListOptions() }
    }

    private func listMenu(multicam: Bool = false) -> some View {
        Menu {
            optionsContent
            if multicam {
                Divider()
                Button("Create multicam", systemImage: "rectangle.split.2x2", action: openMulticam)
                    .disabled(!model.isOpen || model.isDragging)
            }
        } label: {
            Image(systemName: options.filtered ? "line.3.horizontal.decrease.circle.fill" : "arrow.up.arrow.down")
                .frame(width: 44, height: 44)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Sort and filter list")
        .accessibilityValue(options.sort.map { $0.key.title + ($0.ascending ? ", ascending" : ", descending") }
            ?? (finding ? "Name, ascending" : "Import order"))
        .accessibilityIdentifier("project.list.options")
        .help(multicam ? "Sort, filter and create multicam" : "Sort and filter list")
    }

    @ViewBuilder private var optionsContent: some View {
        let sort = options.order(searching: finding)
        Menu {
            Picker("Kind", selection: $options.category) {
                Text("All kinds").tag(nil as MediaCategory?)
                ForEach(MediaCategory.allCases) { kind in Text(kind.title).tag(Optional(kind)) }
            }
            Picker("Usage", selection: $options.usage) {
                Text("Any usage").tag(UsageFilter.any)
                Text("Used").tag(UsageFilter.used)
                Text("Unused").tag(UsageFilter.unused)
            }
        } label: {
            Label(options.filtered ? options.filterTitle : "Filter list", systemImage: "line.3.horizontal.decrease.circle")
        }
        Section("Sort by") {
            ForEach(ProjectListOptions.keys, id: \.self) { key in
                Button {
                    options.choose(key, searching: finding)
                } label: {
                    if sort?.key == key {
                        Label(key.title, systemImage: sort?.ascending == true ? "arrow.up" : "arrow.down")
                    } else { Text(key.title) }
                }
                .accessibilityIdentifier("project.sort." + key.rawValue)
            }
        }
        Button("Reset list", systemImage: "arrow.counterclockwise") { options = ProjectListOptions() }
    }

    private func endSearch() {
        if !listMode { options = ProjectListOptions() }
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
                if area.size.width >= 272 {
                    listMenu()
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
                        Menu("Sort and filter list") { optionsContent }
                    } label: {
                        Image(systemName: options.filtered ? "line.3.horizontal.decrease.circle.fill" : "ellipsis")
                            .frame(width: 44, height: 44)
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

    let options: ProjectListOptions
    let searchIndex: ProjectMediaIndex?
    let query: String?

    init(project: Project, folder: UUID?, allMedia: Bool, query: String?, previous: BinPage?,
         options: ProjectListOptions = ProjectListOptions()) {
        self.options = options
        self.project = project
        self.query = query
        let cache = previous?.project == project ? previous : nil
        let index = (allMedia || query != nil) ? (cache?.searchIndex ?? ProjectMediaIndex(project)) : nil
        searchIndex = index
        if let index {
            bins = []
            smart = []
            items = options.items(in: index, query: query)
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
        media = cache?.media ?? Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

private struct BinList: View {
    @ObservedObject var model: EditorModel
    let folder: UUID?
    var allMedia = false
    var query: String?
    @Binding var options: ProjectListOptions
    @Environment(\.openInSource) private var openSource
    @Environment(\.dynamicTypeSize) private var typeSize
    private struct Request: Equatable {
        let project: Project
        let query: String?
        let options: ProjectListOptions
    }
    let open: (UUID) -> Void
    @State private var page: BinPage?
    @State private var editing: PanelItem?
    @State private var renameID: UUID?
    @State private var rename = ""
    @State private var removing: UUID?

    var body: some View {
        GeometryReader { area in
            listing(size: area.size)
        }
    }

    private func listing(size: CGSize) -> some View {
        let width = size.width
        let columns = ProjectListColumns(size: size, source: openSource != nil,
                                         largeText: !allMedia || typeSize > .xLarge)
        let detailed = !columns.fields.isEmpty
        let showThumbnail = width >= 240
        // Preserve a full add/drag target next to Source and Manage at 132 pt.
        let margin = min(6, max(0, (width - 132) / 2))
        return ScrollView {
            LazyVStack(spacing: 0) {
                if options.filtered && size.height >= 180 {
                    Button { options.category = nil; options.usage = .any } label: {
                        HStack {
                            Text(options.filterTitle)
                            Image(systemName: "xmark")
                        }
                        .font(.caption).frame(minHeight: 44)
                    }
                    .accessibilityHint("Clear list filters")
                }
                if let page, page.query == query, page.options == options {
                    ForEach(page.bins) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.fill")
                    }
                    ForEach(page.smart) { bin in
                        folderButton(bin.name, id: bin.id, symbol: "folder.badge.gearshape")
                    }
                    ForEach(page.items) { item in
                        if let source = page.media[item.mediaID] {
                            HStack(spacing: 0) {
                                row(item, source: source, showThumbnail: showThumbnail, columns: columns)
                                if detailed && openSource != nil && source.kind != .video && source.kind != .audio {
                                    Color.clear.frame(width: 44, height: 44)
                                } else {
                                    SourceOpenButton(id: item.id, media: source, name: item.name)
                                }
                                Button { editing = item } label: {
                                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                                }.accessibilityLabel("Manage " + item.name)
                            }
                            .overlay(alignment: .bottom) { Divider() }
                        }
                    }
                    if page.bins.isEmpty && page.smart.isEmpty && page.items.isEmpty {
                        Text(query != nil || options.filtered ? "No matching media" : allMedia ? "No project media" : "No items in this bin")
                            .font(.footnote).foregroundStyle(.secondary).padding(.vertical)
                    }
                } else {
                    ProgressView(query == nil ? "Opening bin…" : "Searching…").font(.footnote)
                }
            }
            .padding(.horizontal, margin)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if detailed { header(columns).padding(.horizontal, margin) }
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
        .task(id: model.isDragging ? nil : Request(project: model.rootProject, query: query, options: options)) {
            guard !model.isDragging else { return }
            let project = model.rootProject
            if page?.project == project && page?.query == query && page?.options == options { return }
            if query?.isEmpty == false && page?.query != query {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            let previous = page
            let result = await Task.detached(priority: .userInitiated) { [folder, allMedia, query, options] in
                BinPage(project: project, folder: folder, allMedia: allMedia, query: query, previous: previous, options: options)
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

    private func header(_ columns: ProjectListColumns) -> some View {
        HStack(spacing: 0) {
            sortHeader(.name)
            ForEach(columns.fields, id: \.self) { key in
                sortHeader(key).frame(width: ProjectListColumns.width(key))
            }
            Color.clear.frame(width: columns.actions, height: 44)
        }
        .background(WorkspaceStrip.surface)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func sortHeader(_ key: MediaSortKey) -> some View {
        let order = options.order(searching: query != nil)
        let active = order?.key == key
        let ascending = order?.ascending == true
        return Button {
            options.choose(key, searching: query != nil)
        } label: {
            HStack(spacing: 3) {
                Text(ProjectListColumns.label(key))
                if active { Image(systemName: ascending ? "arrow.up" : "arrow.down").font(.system(size: 10)) }
            }
            .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(active ? Studio.sky : Studio.muted)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if active { Rectangle().fill(Studio.sky).frame(height: 2) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sort by " + key.title)
        .accessibilityValue(active ? (ascending ? "Ascending" : "Descending") : "Unsorted")
        .accessibilityIdentifier("project.column." + key.rawValue)
    }

    private func row(_ item: PanelItem, source: MediaItem, showThumbnail: Bool, columns: ProjectListColumns) -> some View {
        let kind = item.isSubclip ? "Subclip" : item.category.title
        let duration = model.rootProject.settings.frameRate.timecode(item.duration)
        let usage = item.usageCount == 0 ? "Unused" : item.usageCount == 1 ? "1 use" : "\(item.usageCount) uses"
        let resolution = ProjectListColumns.value(.resolution, item: item, duration: duration)
        let fps = ProjectListColumns.value(.frameRate, item: item, duration: duration)
        let extra: String? = {
            guard let key = options.sort?.key, !columns.fields.contains(key) else { return nil }
            switch key {
            case .frameRate: return fps == "—" ? "—" : fps + " fps"
            case .resolution: return resolution
            case .duration: return ProjectListColumns.value(.duration, item: item, duration: duration)
            default: return nil
            }
        }()
        let details = [item.duration > .zero ? "\(kind), \(duration)" : kind, usage,
                       resolution == "—" ? nil : resolution, fps == "—" ? nil : fps + " fps", item.label?.title,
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
            HStack(spacing: 0) {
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
                            if let extra {
                                Text(extra)
                            } else if !columns.fields.isEmpty {
                                Text(kind)
                            } else if item.duration > .zero {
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
                ForEach(columns.fields, id: \.self) { key in
                    Text(key == .resolution ? resolution : key == .frameRate ? fps :
                         ProjectListColumns.value(key, item: item, duration: duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Studio.muted)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(width: ProjectListColumns.width(key))
                }
            }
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

    var body: some View {
        let middle = range.map { $0.start + $0.duration.scaled(by: 0.5) } ?? .zero
        Color.black
            .frame(width: 44, height: 30)
            .overlay {
                // A short subclip can fit entirely between two ordinary
                // half-second samples. Show its own picture at the midpoint.
                ProjectPicture(model: model, item: source, time: middle, placeholder: "film", exact: range != nil)
                    .foregroundStyle(.tint)
            }
    }
}
