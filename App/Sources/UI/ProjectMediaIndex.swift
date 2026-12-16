import EditorCore

/// Freeze the expensive part of project search once per project snapshot.
/// Each query still uses the same bin rules, matching and sorting as a smart bin.
struct ProjectMediaIndex: Sendable {
    let project: Project
    let items: [PanelItem]

    init(_ project: Project) {
        self.project = project
        items = project.panelItems()
    }

    func results(matching filter: MediaFilter, sortedBy sort: MediaSort) -> [PanelItem] {
        let matches = items.filter { item in
            filter.matches(item, inScope: project.binScope(filter.scope, holds: item.bin))
        }
        return Project.sorted(matches, by: sort)
    }
}

/// Inline list options. Nil sort preserves the grid's original import order
/// (not file timestamps), or the existing alphabetical search order.
struct ProjectListOptions: Equatable, Sendable {
    static let keys: [MediaSortKey] = [.name, .duration, .usage, .resolution, .frameRate]
    var sort: MediaSort?
    var category: MediaCategory?
    var usage: UsageFilter = .any

    var filtered: Bool { category != nil || usage != .any }
    var filterTitle: String {
        let uses = usage == .any ? nil : (usage == .used ? "Used" : "Unused")
        return [category?.title, uses].compactMap { $0 }.joined(separator: " · ")
    }

    func order(searching: Bool) -> MediaSort? { sort ?? (searching ? MediaSort() : nil) }

    mutating func choose(_ key: MediaSortKey, searching: Bool) {
        let current = order(searching: searching)
        let ascending = current?.key == key ? current?.ascending == false : key == .name
        sort = MediaSort(key, ascending: ascending)
    }

    func filter(query: String?) -> MediaFilter {
        var filter = MediaFilter(text: query ?? "", usage: usage)
        if let category { filter.categories = [category] }
        filter.includeSubclips = query != nil
        return filter
    }

    func items(in index: ProjectMediaIndex, query: String?) -> [PanelItem] {
        let filter = filter(query: query)
        if let sort = order(searching: query != nil) {
            return index.results(matching: filter, sortedBy: sort)
        }
        if !filtered { return index.items.filter { !$0.isSubclip } }
        return index.items.filter { filter.matches($0, inScope: true) }
    }
}
