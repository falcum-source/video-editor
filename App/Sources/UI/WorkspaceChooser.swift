import SwiftUI

/// The chooser lives below the project bar so the Home button stays reachable.
/// Saved layouts are read only while the chooser is open.
struct WorkspaceChooser: View {
    let current: WorkspaceConfiguration
    let previous: WorkspaceConfiguration?
    let apply: (WorkspaceConfiguration) -> Void
    let close: () -> Void

    @AppStorage("workspace.savedLayouts") private var data = Data()
    @State private var naming = false
    @State private var rename: NamedWorkspace?
    @State private var name = ""
    @FocusState private var editing: Bool
    @State private var request: Confirmation?
    @State private var issue: String?

    private enum Confirmation: Identifiable {
        case replace(NamedWorkspace), delete(NamedWorkspace), reset
        var id: String {
            switch self {
            case .replace(let entry): "update" + entry.id.uuidString
            case .delete(let entry): "delete" + entry.id.uuidString
            case .reset: "reset"
            }
        }
    }

    var body: some View {
        let saved = WorkspaceCollection(data: data)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(naming ? (rename == nil ? "Save workspace" : "Rename workspace") : "Workspaces")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 14)
                Spacer(minLength: 4)
                Button(action: close) {
                    WorkspaceIcon(symbol: "xmark")
                }
                .accessibilityLabel("Close workspaces")
                .keyboardShortcut(naming ? nil : .cancelAction)
            }
            .background { WorkspaceStrip() }
            ScrollView {
                VStack(spacing: 0) {
                    if let issue {
                        Text(issue).font(.footnote).foregroundStyle(Studio.gold)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    if naming {
                        nameEditor
                    } else {
                        if let previous, previous != current {
                            option("Previous workspace", detail: "Before your last switch", layout: previous)
                            Divider()
                        }
                        ForEach(WorkspacePreset.allCases, id: \.self) { preset in
                            option(preset.rawValue, detail: preset.caption, layout: preset.layout)
                                .accessibilityIdentifier("workspace." + preset.rawValue)
                        }
                        Divider()
                        if let saved {
                            Button {
                                beginNaming(nil)
                            } label: {
                                Label("Save current workspace", systemImage: "plus")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .contentShape(Rectangle())
                            }
                            .foregroundStyle(Studio.sky)
                            .accessibilityIdentifier("workspace.save")
                            ForEach(saved.entries) { entry in
                                Divider()
                                HStack(spacing: 0) {
                                    option(entry.name, detail: nil, layout: entry.layout)
                                    Menu {
                                        Button("Rename", systemImage: "pencil") { beginNaming(entry) }
                                        Button("Update from current layout", systemImage: "arrow.triangle.2.circlepath") {
                                            request = .replace(entry)
                                        }
                                        Button("Delete", systemImage: "trash", role: .destructive) {
                                            request = .delete(entry)
                                        }
                                    } label: {
                                        WorkspaceIcon(symbol: "ellipsis")
                                    }
                                    .accessibilityLabel("Manage " + entry.name)
                                }
                            }
                        } else {
                            Text("Saved workspaces couldn’t be read. Your current layout is unchanged.")
                                .foregroundStyle(Studio.muted).padding(10)
                            Button(role: .destructive) { request = .reset } label: {
                                Text("Clear unreadable workspaces").frame(minHeight: 44).contentShape(Rectangle())
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(.footnote)
        .buttonStyle(.plain)
        .tint(Studio.sky)
        .frame(maxWidth: 384, maxHeight: naming ? 220 : (previous == nil && saved?.entries.isEmpty == true ? 402 : 526))
        .background(WorkspaceStrip.surface)
        .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) {
            if naming { cancelNaming() } else { close() }
        }
        .alert(item: $request, content: confirm)
    }

    private func option(_ title: String, detail: String?, layout: WorkspaceConfiguration) -> some View {
        Button {
            apply(layout)
        } label: {
            HStack(spacing: 12) {
                WorkspaceThumbnail(layout: layout).frame(width: 66, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium).lineLimit(2)
                    if let detail { Text(detail).font(.caption).foregroundStyle(Studio.muted) }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 2)
                if layout == current {
                    Image(systemName: "checkmark").foregroundStyle(Studio.sky)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(layout == current ? Studio.sky.opacity(0.09) : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail ?? "Apply saved workspace")
        .accessibilityAddTraits(layout == current ? .isSelected : [])
    }

    private var nameEditor: some View {
        VStack(spacing: 8) {
            TextField("Workspace name", text: $name)
                .autocorrectionDisabled()
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(Studio.canvas)
                .focused($editing)
                .submitLabel(.done)
                .onSubmit(save)
                .accessibilityIdentifier("workspace.name")
            HStack {
                Button(action: cancelNaming) {
                    Text("Cancel").frame(minWidth: 60, minHeight: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(action: save) {
                    Text("Save").fontWeight(.semibold).foregroundStyle(Studio.sky)
                        .frame(minWidth: 60, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("workspace.confirm")
            }
        }
        .padding(12)
        .onAppear { editing = true }
    }

    private func cancelNaming() {
        naming = false
        issue = nil
    }

    private func beginNaming(_ entry: NamedWorkspace?) {
        name = entry?.name ?? ""
        rename = entry
        naming = true
        issue = nil
    }

    private func save() {
        update { try $0.save(rename?.layout ?? current, name: name, replacing: rename) }
        if issue == nil { naming = false }
    }

    private func update(_ change: (inout WorkspaceCollection) throws -> Void) {
        do {
            guard var list = WorkspaceCollection(data: data) else { throw WorkspaceCollection.Problem.invalid }
            try change(&list)
            data = try list.data()
            issue = nil
        } catch let error as WorkspaceCollection.Problem {
            issue = error.rawValue
        } catch {
            issue = "Couldn’t save this workspace."
        }
    }

    private func confirm(_ action: Confirmation) -> Alert {
        switch action {
        case .replace(let entry):
            return Alert(title: Text("Update “\(entry.name)”?"), message: Text("Replace its saved panel positions with the current layout."),
                         primaryButton: .default(Text("Update")) {
                             update { try $0.save(current, name: entry.name, replacing: entry) }
                         }, secondaryButton: .cancel())
        case .delete(let entry):
            return Alert(title: Text("Delete “\(entry.name)”?"), message: Text("The open layout and projects stay unchanged."),
                         primaryButton: .destructive(Text("Delete")) { update { try $0.remove(entry) } },
                         secondaryButton: .cancel())
        case .reset:
            return Alert(title: Text("Clear all saved workspaces?"), message: Text("The open layout and projects stay unchanged."),
                         primaryButton: .destructive(Text("Clear")) {
                             if WorkspaceCollection(data: data) == nil { data = Data() }
                         }, secondaryButton: .cancel())
        }
    }
}

private struct WorkspaceThumbnail: View {
    let layout: WorkspaceConfiguration

    var body: some View {
        let canvas = CGSize(width: 1194, height: 764)
        let tiles = layout.tiles(in: canvas)
        Canvas { context, size in
            for tile in tiles {
                let box = tile.rect.applying(CGAffineTransform(scaleX: size.width / canvas.width, y: size.height / canvas.height))
                let color = tile.pane == .program ? Studio.sky : (tile.pane == .sequence ? Studio.mint : Studio.muted)
                context.fill(Path(box), with: .color(Studio.canvas))
                let surface = Path(box.insetBy(dx: 0.6, dy: 0.6))
                context.fill(surface, with: .color(color.opacity(tile.pane == .program ? 0.50 : 0.28)))
                if tile.floating { context.stroke(surface, with: .color(.white), lineWidth: 0.8) }
            }
        }
        .background(Studio.canvas)
        .accessibilityHidden(true)
    }
}
