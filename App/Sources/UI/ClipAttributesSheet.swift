import EditorCore
import SwiftUI

struct ClipAttributesMenu: View {
    let model: EditorModel

    var body: some View {
        Menu {
            Button("Copy clip for attributes", systemImage: "doc.on.doc") {
                model.perform(actionID: "edit.copy")
            }
            Button("Paste Attributes", systemImage: "paintbrush") {
                if !model.perform(actionID: "edit.pasteAttributes") {
                    model.message = "Copy a clip in Destinova Studio first."
                }
            }
            Button("Remove Attributes", systemImage: "paintbrush.slash") {
                model.perform(actionID: "edit.removeAttributes")
            }
        } label: {
            Label("Clip attributes", systemImage: "slider.horizontal.3")
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(.tint)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
        }
        .accessibilityLabel("Clip attributes")
    }
}

private struct AttributeDraft: Identifiable {
    let id = UUID()
    let targets: [UUID]
    let source: (picture: Clip, sound: Clip)?
    let available: ClipAttributes
    let initial: ClipAttributes
    let missingLook: Bool
}

// Keep one listener above the movable panels. Shortcuts work even with Effect Controls closed.
struct ClipAttributeRequests: ViewModifier {
    let model: EditorModel
    let blocked: Bool
    @State private var draft: AttributeDraft?
    @State private var pending: (AttributeDraft, ClipAttributes)?

    func body(content: Content) -> some View {
        content
            .onReceive(model.interfaceRequests) { request in
                guard request.actionID == "edit.pasteAttributes" || request.actionID == "edit.removeAttributes",
                      !blocked, draft == nil, !model.isDragging, model.isOpen, model.message == nil else { return }
                open(pasting: request.actionID == "edit.pasteAttributes")
            }
            .sheet(item: $draft, onDismiss: applyPending) { item in
                ClipAttributesSheet(draft: item, chosen: item.initial) { chosen in
                    pending = (item, chosen)
                    draft = nil
                }
            }
    }

    private func open(pasting: Bool) {
        let ids = model.selectedIDs
        guard !ids.isEmpty else { return }
        var available = ClipAttributes()
        for id in ids {
            guard let at = model.project.locate(id), !model.project.tracks[at.track].locked else {
                model.message = "Unlock all selected tracks before editing attributes."
                return
            }
            available.formUnion(model.project.attributesApplicable(to: id))
        }

        // Read the pasteboard only on an explicit paste. Keep the source alongside its defaults
        // (the same attributesSet used by clipboardAttributes) in case another window copies a clip.
        let board = pasting ? model.clipboardContents() : nil
        let source = board?.attributeSource
        if pasting && source == nil {
            if model.message == nil { model.message = "Copy a clip in Destinova Studio first." }
            return
        }
        var missingLook = false
        if available.contains(.color), let look = source?.picture.color.lut?.importedID,
           !model.importedLUTs.contains(where: { $0.id == look }) {
            missingLook = true
            available.remove(.color)
        }
        let initial = board?.attributesSet ?? model.selectionAttributes
        model.player.pause()
        draft = AttributeDraft(targets: ids, source: source, available: available,
                               initial: initial.intersection(available), missingLook: missingLook)
    }

    // The editor can present any error from the model once the sheet has closed.
    private func applyPending() {
        guard let (item, chosen) = pending else { return }
        pending = nil
        guard model.selectedIDs == item.targets, model.isOpen, !model.isDragging else {
            model.message = "The selection changed. Choose attributes again."
            return
        }
        if let source = item.source {
            guard let current = model.clipboardContents()?.attributeSource, current == source else {
                if model.message == nil { model.message = "The copied clip changed. Choose attributes again." }
                return
            }
            model.pasteAttributes(chosen)
        } else {
            model.removeAttributes(chosen)
        }
    }
}

private struct ClipAttributesSheet: View {
    let draft: AttributeDraft
    @State var chosen: ClipAttributes
    let apply: (ClipAttributes) -> Void
    @Environment(\.dismiss) private var dismiss
    private var pasting: Bool { draft.source != nil }
    private let sky = Color(red: 0.62, green: 0.82, blue: 1)

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(pasting ? "Paste Attributes" : "Remove Attributes").font(.headline)
                Spacer()
                Button { dismiss() } label: {
                    Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .foregroundStyle(sky)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let count = draft.targets.count
                    Text(count == 1 ? "1 selected clip" : "\(count) selected clips, including linked and grouped clips")
                        .bold()
                    Text(pasting ? "Replace checked settings with those of the copied clip. Unchecked settings stay as they are."
                                 : "Reset checked settings to their defaults. You can undo this in one step.")
                        .foregroundStyle(.secondary)
                    if draft.missingLook {
                        Text("Colour needs a custom LUT missing from this project. Paste the whole source clip first to bring it over.")
                            .foregroundStyle(.orange)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 222), spacing: 6)], spacing: 6) {
                        ForEach(ClipAttributes.named.indices, id: \.self) { index in
                            let row = ClipAttributes.named[index]
                            checkbox(row.attribute, title: row.title)
                        }
                    }
                    if chosen.contains(.speed) {
                        Text("Speed changes can shift later clips.").foregroundStyle(.orange)
                    }
                }
            }
            HStack(spacing: 10) {
                let all = chosen == draft.available
                Button { chosen = all ? [] : draft.available } label: {
                    Text(all ? "Clear all" : "Select all")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                }
                .foregroundStyle(sky)
                Button { apply(chosen) } label: {
                    Text(pasting ? "Paste" : "Remove").bold()
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(.black)
                        .background(sky, in: RoundedRectangle(cornerRadius: 5))
                }
                .disabled(chosen.isEmpty)
                .opacity(chosen.isEmpty ? 0.45 : 1)
                .accessibilityIdentifier("attributes.apply")
            }
        }
        .padding(16)
        .font(.subheadline)
        .buttonStyle(.plain)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15))
        .preferredColorScheme(.dark)
    }

    private func checkbox(_ attribute: ClipAttributes, title: String) -> some View {
        let checked = chosen.contains(attribute)
        let enabled = draft.available.contains(attribute)
        return Button {
            chosen.formSymmetricDifference(attribute)
        } label: {
            HStack {
                Image(systemName: checked ? "checkmark.square.fill" : "square").foregroundStyle(sky)
                Text(title).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(checked ? sky.opacity(0.14) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.42)
        .accessibilityLabel(title)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("attributes.\(title)")
    }
}
