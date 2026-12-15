import EditorCore
import SwiftUI

struct MediaSearch: View {
    @ObservedObject var model: EditorModel
    let folder: UUID?
    let open: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var filter = MediaFilter()
    @State private var sort = MediaSort()
    @State private var results: [PanelItem] = []
    @State private var completed: Query?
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
                    Section("\(results.count) results") {
                        ForEach(results) { item in
                            NavigationLink {
                                MediaInspector(model: model, item: item, embedded: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).lineLimit(1)
                                    Text("\(item.category.title) · \(item.usageCount) uses · \(item.rating) stars")
                                        .font(.caption).foregroundStyle(.secondary)
                                }.frame(minHeight: 44)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Find media")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filter.text, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Name, notes or codec")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Save search") { name = filter.text; save = true }
                }
            }
            .alert("New smart bin", isPresented: $save) {
                TextField("Name", text: $name)
                Button("Save") {
                    let parent = folder.flatMap { model.panel.bin($0)?.id }
                    if let id = model.addSmartBin(name: name, filter: filter, sort: sort, in: parent) {
                        open(id)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                let found = await Task.detached(priority: .userInitiated) {
                    query.project.panelItems(matching: query.filter, sortedBy: query.sort)
                }.value
                guard !Task.isCancelled else { return }
                results = found
                completed = query
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let folder, let smart = model.panel.smartBin(folder) {
                filter = smart.filter
                sort = smart.sort
            } else if let folder {
                filter.scope = .under(folder)
            }
        }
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
