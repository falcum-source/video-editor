import EditorCore
import SwiftUI

struct MediaSearch: View {
    @ObservedObject var model: EditorModel
    let folder: UUID?
    var initialText: String?
    var initialOptions = ProjectListOptions()
    let open: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var filter = MediaFilter()
    @State private var sort = MediaSort()
    @State private var index: ProjectMediaIndex?
    @State private var results: [PanelItem] = []
    @State private var completed: Query?
    @State private var selecting = false
    @State private var selection = Set<UUID>()
    @State private var original: SmartBin?
    @State private var initialized = false
    @State private var showFilters = false
    @State private var save = false
    @State private var name = ""

    private struct Query: Equatable {
        let project: Project
        let filter: MediaFilter
        let sort: MediaSort
    }

    var body: some View {
        let query = Query(project: model.rootProject, filter: filter, sort: sort)
        NavigationStack {
            List {
                DisclosureGroup("Filters and sort", isExpanded: $showFilters) {
                    filters
                }
                if completed != query {
                    ProgressView("Searching…")
                } else if results.isEmpty {
                    Text("No matching media").foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(results) { item in
                            if selecting {
                                Button {
                                    if !selection.insert(item.id).inserted { selection.remove(item.id) }
                                } label: {
                                    HStack {
                                        Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        details(item)
                                    }
                                }
                                .accessibilityValue(selection.contains(item.id) ? "Selected" : "Not selected")
                            } else {
                                NavigationLink {
                                    MediaInspector(model: model, item: item, embedded: true)
                                } label: { details(item) }
                            }
                        }
                    } header: {
                        HStack {
                            Text("\(results.count) results")
                            Spacer()
                            Button(selecting ? "Done" : "Select") {
                                selection.removeAll()
                                selecting.toggle()
                            }.frame(minHeight: 44)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting && completed == query && !results.isEmpty {
                    selectionBar
                }
            }
            .navigationTitle("Find media")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filter.text, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Name, notes or codec")
            // Keep Save search available while the search field is active on compact screens.
            .keepMediaSearchActionsVisible()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if let original {
                        Menu("Save") {
                            Button("Update smart bin") {
                                if model.updateSmartBin(original.id, filter: filter, sort: sort) { dismiss() }
                            }
                            .disabled(model.panel.smartBin(original.id) != original ||
                                      (original.filter == filter && original.sort == sort))
                            Button("Save as new bin") { name = filter.text; save = true }
                        }
                    } else {
                        Button("Save search") { name = filter.text; save = true }
                    }
                }
            }
            .alert("New smart bin", isPresented: $save) {
                TextField("Name", text: $name)
                Button("Save") {
                    let parent = original?.parent ?? folder.flatMap { model.panel.bin($0)?.id }
                    if let id = model.addSmartBin(name: name, filter: filter, sort: sort, in: parent) {
                        open(id)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .task(id: query.project) {
                guard index?.project != query.project else { return }
                let snapshot = await Task.detached(priority: .userInitiated) {
                    ProjectMediaIndex(query.project)
                }.value
                guard !Task.isCancelled else { return }
                index = snapshot
            }
            .task(id: index?.project == query.project ? query : nil) {
                guard let index, index.project == query.project else { return }
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                let found = await Task.detached(priority: .userInitiated) {
                    index.results(matching: query.filter, sortedBy: query.sort)
                }.value
                guard !Task.isCancelled else { return }
                selection.formIntersection(found.map(\.id))
                if found.isEmpty { selecting = false }
                results = found
                completed = query
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let initialText {
                filter = initialOptions.filter(query: initialText)
                sort = initialOptions.sort ?? MediaSort()
                showFilters = true
            }
            if let folder, let smart = model.panel.smartBin(folder) {
                original = smart
                filter = smart.filter
                sort = smart.sort
            } else if let folder {
                filter.scope = .under(folder)
            }
        }
    }

    private func details(_ item: PanelItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.name).lineLimit(1)
            Text("\(item.category.title) · \(item.usageCount) uses · \(item.rating) stars")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(minHeight: 44)
    }

    private func change(_ apply: ([UUID]) -> Bool) {
        let ids = results.map(\.id).filter { selection.contains($0) }
        guard !ids.isEmpty, completed?.project == model.rootProject, apply(ids) else { return }
        selecting = false
        selection.removeAll()
    }

    private var selectionBar: some View {
        HStack {
            Button(selection.count == results.count ? "Clear" : "Select all") {
                if selection.count == results.count { selection.removeAll() }
                else { selection = Set(results.map(\.id)) }
            }
            Spacer()
            Menu("Edit selection (\(selection.count))") {
                Menu("Move to bin") {
                    Button("Top level") { change { model.moveToBin($0, nil) } }
                    ForEach(model.panel.bins) { bin in
                        Button(model.binPath(bin.id).map(\.name).joined(separator: " / ")) {
                            change { model.moveToBin($0, bin.id) }
                        }
                    }
                }
                Menu("Flag") {
                    ForEach(MediaFlag.allCases, id: \.self) { flag in
                        Button(flag.title) { change { model.setFlag(flag, of: $0) } }
                    }
                }
                Menu("Label") {
                    Button("No label") { change { model.setLabel(nil, of: $0) } }
                    ForEach(MediaLabel.allCases) { label in
                        Button(label.title) { change { model.setLabel(label, of: $0) } }
                    }
                }
                Menu("Rating") {
                    ForEach(0...5, id: \.self) { stars in
                        Button("\(stars) stars") { change { model.setRating(stars, of: $0) } }
                    }
                }
            }
            .disabled(selection.isEmpty || model.isDragging || !model.isOpen)
        }
        .frame(minHeight: 48)
        .padding(.horizontal)
        .background(.bar)
    }

    @ViewBuilder private var filters: some View {
        Picker("Sort by", selection: $sort.key) {
            ForEach(MediaSortKey.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Toggle("Ascending", isOn: $sort.ascending)
        Picker("Where", selection: $filter.scope) {
            Text("All media").tag(BinScope.everywhere)
            Text("Top level").tag(BinScope.inside(nil))
            ForEach(model.panel.bins) { bin in Text(bin.name).tag(BinScope.under(bin.id)) }
        }
        Picker("Kind", selection: $filter.categories) {
            Text("All kinds").tag(Set<MediaCategory>())
            ForEach(MediaCategory.allCases) { Text($0.title).tag(Set([$0])) }
        }
        Picker("Orientation", selection: $filter.shape) {
            Text("Any").tag(nil as PictureShape?)
            ForEach(PictureShape.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Optional($0)) }
        }
        Picker("Minimum short side", selection: $filter.minShortSide) {
            Text("Any").tag(nil as Int?)
            ForEach([720, 1080, 1440, 2160, 4320], id: \.self) { Text("\($0) px").tag(Optional($0)) }
        }
        Picker("Usage", selection: $filter.usage) {
            ForEach(UsageFilter.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }
        Picker("Flag", selection: $filter.flags) {
            Text("Any").tag(Set<MediaFlag>())
            ForEach(MediaFlag.allCases, id: \.self) { Text($0.title).tag(Set([$0])) }
        }
        Picker("Label", selection: $filter.labels) {
            Text("Any").tag(Set<MediaLabel>())
            ForEach(MediaLabel.allCases) { Text($0.title).tag(Set([$0])) }
        }
        Stepper("At least \(filter.minRating) stars", value: $filter.minRating, in: 0...5)
        Toggle("Include subclips", isOn: $filter.includeSubclips)
        Button("Reset filters") { filter = MediaFilter(text: filter.text); sort = MediaSort() }
    }
}

private extension View {
    @ViewBuilder
    func keepMediaSearchActionsVisible() -> some View {
        if #available(iOS 17.1, *) {
            searchPresentationToolbarBehavior(.avoidHidingContent)
        } else {
            self
        }
    }
}
