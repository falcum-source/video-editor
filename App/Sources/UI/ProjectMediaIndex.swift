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
