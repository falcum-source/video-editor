import EditorCore
import SwiftUI

struct ProjectVersions: View {
    let model: EditorModel
    @ObservedObject var keeper: VersionKeeper

    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var renaming: ProjectVersion?
    @State private var name = ""
    @State private var restoring: ProjectVersion?
    @State private var deleting: ProjectVersion?
    @State private var busy = false
    @State private var notice: String?

    private static let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private static let card = Color(red: 0.137, green: 0.153, blue: 0.196)
    private static let panel = Color(red: 0.106, green: 0.118, blue: 0.149)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    Button { editName(nil) } label: {
                        Label("Save version", systemImage: "plus.square")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Self.sky.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Text("Named versions stay until you delete them. Versions share this project’s media.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 8)
                    if keeper.versions.isEmpty {
                        ContentUnavailableView("No versions yet", systemImage: "clock.arrow.circlepath",
                                               description: Text("Save your first cut or keep editing for automatic versions."))
                    }
                    ForEach(keeper.versions) { version in
                        row(version)
                    }
                }
                .padding(12)
            }
            .safeAreaInset(edge: .bottom) {
                if let notice = keeper.writeWarning ?? notice {
                    Text(notice)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Self.sky)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Self.card)
                }
            }
            .background(Self.panel)
            .navigationTitle("Versions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                        .disabled(busy)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Self.sky)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay {
            if busy {
                ProgressView("Restoring version…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .alert(renaming == nil ? "Save version" : "Rename version", isPresented: $naming) {
            TextField("Version name", text: $name)
            Button(renaming == nil ? "Save" : "Rename", action: saveName)
                .disabled(renaming != nil && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(renaming == nil ? "Leave the name blank for a numbered version." : "Renaming keeps this version until you delete it.")
        }
        .alert("Restore version?", isPresented: presented($restoring), presenting: restoring) { version in
            Button("Restore", role: .destructive) { restore(version, asCopy: false) }
            Button("Cancel", role: .cancel) {}
        } message: { version in
            Text("Replace the current edit with “\(version.name)” and return to the main timeline? You can undo this change.")
        }
        .alert("Delete version?", isPresented: presented($deleting), presenting: deleting) { version in
            Button("Delete", role: .destructive) {
                notice = model.deleteVersion(version.id, reviewed: version)
                    ? nil : "Couldn’t delete this version. Check its current name and try again."
            }
            Button("Cancel", role: .cancel) {}
        } message: { version in
            Text("Permanently remove “\(version.name)”? Your current edit and media stay intact.")
        }
    }

    private func row(_ version: ProjectVersion) -> some View {
        let duration = Duration.seconds(version.duration.seconds).formatted(.time(pattern: .hourMinuteSecond))
        let clips = version.clipCount == 1 ? "1 clip" : "\(version.clipCount) clips"
        return HStack(spacing: 8) {
            Image(systemName: version.isPinned ? "pin.fill" : "clock")
                .foregroundStyle(version.isPinned ? Self.sky : Color.secondary)
                .frame(width: 20)
                .accessibilityLabel(version.isPinned ? "Kept" : "Automatic")
            VStack(alignment: .leading, spacing: 3) {
                Text(version.name).font(.subheadline.weight(.semibold))
                Text(version.created.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                Text("\(clips) · \(duration)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Menu {
                Button("Restore as copy", systemImage: "plus.square.on.square") { restore(version, asCopy: true) }
                Button("Restore", systemImage: "clock.arrow.circlepath") { restoring = version }
                Divider()
                Button("Rename", systemImage: "pencil") { editName(version) }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = version }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Options for \(version.name)")
            .accessibilityValue(version.created.formatted())
        }
        .padding(.vertical, 9)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .background(Self.card, in: RoundedRectangle(cornerRadius: 5))
    }

    private func presented(_ value: Binding<ProjectVersion?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func editName(_ version: ProjectVersion?) {
        renaming = version
        name = version?.name ?? ""
        naming = true
    }

    private func saveName() {
        notice = nil
        if let renaming {
            if !model.renameVersion(renaming.id, to: name, reviewed: renaming) {
                notice = "Couldn’t rename this version. Check its current name and try again."
            }
        } else {
            model.saveVersion(name: name)
            if model.message != nil { dismiss() }
        }
    }

    private func restore(_ version: ProjectVersion, asCopy: Bool) {
        guard !busy else { return }
        busy = true
        notice = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                try await model.restoreVersion(version, asCopy: asCopy)
                if asCopy && model.message == nil {
                    notice = "Copy added to Projects. Your current edit is unchanged."
                } else {
                    dismiss()
                }
            } catch {
                notice = "Couldn’t restore “\(version.name)”. \(error.localizedDescription)"
            }
        }
    }
}
