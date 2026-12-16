import EditorCore
import SwiftUI

struct SharedEffectPanel: View {
    let model: EditorModel
    let group: EffectSelection
    let controls: Bool
    let reader: ScrollViewProxy
    let viewport: CGFloat
    let width: CGFloat
    @Binding var browser: EffectBrowserState
    let revealControls: () -> Void

    @State private var expanded: UUID?
    @State private var removing: SharedEffect?
    @Environment(\.dynamicTypeSize) private var typeSize
    private struct Anchor: Hashable { let id: UUID }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(controls ? "Shared effects · \\(group.clips.count) clips" : "Add to \\(group.clips.count) video clips")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Studio.sky)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .background { WorkspaceStrip() }
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("effect.shared.header")
            if group.blocked {
                Text("Show and unlock all selected video tracks or change the selection.")
                    .font(.caption).foregroundStyle(Studio.muted)
            } else if controls {
                stack
            } else {
                EffectBrowser(model: model, state: $browser, width: width, clip: group.clips.first,
                              group: group, revealControls: revealControls)
            }
        }
        .disabled(!model.isOpen || model.isRecordingVoiceOver)
    }

    private var stack: some View {
        let rows = group.shared
        return VStack(alignment: .leading, spacing: 4) {
            if rows.isEmpty {
                Text("No shared effects. Add one from Effects to edit all selected video clips.")
                    .font(.caption).foregroundStyle(Studio.muted)
            } else {
                Text("Matched by type and order. — means mixed values.")
                    .font(.caption2).foregroundStyle(Studio.muted)
                ForEach(rows) { row in
                    card(row)
                        .id(row.effects.map(\.id))
                }
            }
        }
        .onChange(of: rows.map(\.id), initial: true) { old, new in
            if old == new { expanded = new.last }
            else if let added = new.last(where: { !old.contains($0) }) { expanded = added }
            else if let expanded, !new.contains(expanded) { self.expanded = nil }
        }
        .onChange(of: expanded) { _, id in
            if let id { reader.scrollTo(Anchor(id: id)) }
        }
        .confirmationDialog("Remove this effect from all \\(group.clips.count) clips?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { row in
            Button("Remove \\(row.effects[0].kind.title)", role: .destructive) {
                guard !model.isDragging else { return }
                model.editShared(row, .remove, action: "Remove effects")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func card(_ row: SharedEffect) -> some View {
        let effect = row.effects[0]
        let open = expanded == row.id
        return VStack(spacing: 0) {
            Group {
                if width < 208 || typeSize.isAccessibilitySize {
                    VStack(spacing: 0) {
                        disclosure(row, open: open).padding(.horizontal, 6)
                        HStack(spacing: 0) { toggle(row); Spacer(minLength: 0); remove(row) }
                    }
                } else {
                    HStack(spacing: 0) { toggle(row); disclosure(row, open: open); remove(row) }
                }
            }
            .disabled(model.isDragging)
            .buttonStyle(.plain)
            .background { WorkspaceStrip() }
            if open {
                ForEach(effect.kind.parameters, id: \.key) { parameter in
                    Divider()
                    EffectParameterSlider(model: model, player: model.player, clip: group.clips[0],
                                          effect: effect, parameter: parameter, shared: row)
                }
            }
        }
        .background(WorkspaceStrip.surface)
        .background(alignment: .top) {
            Color.clear.frame(height: min(160, max(0, viewport - 2))).id(Anchor(id: row.id)).allowsHitTesting(false)
        }
        .overlay { Rectangle().strokeBorder(Studio.line).allowsHitTesting(false) }
    }

    private func disclosure(_ row: SharedEffect, open: Bool) -> some View {
        Button {
            expanded = open ? nil : row.id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                Text("\\(row.index + 1). \\(row.effects[0].kind.title)")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func toggle(_ row: SharedEffect) -> some View {
        let effect = row.effects[0]
        return Button {
            guard !model.isDragging else { return }
            model.editShared(row, .enable(row.mixedEnabled || !effect.enabled), action: "Toggle effects")
        } label: {
            Text(row.mixedEnabled ? "—" : "ƒx").italic().font(.callout)
                .foregroundStyle(effect.enabled || row.mixedEnabled ? Studio.sky : Studio.muted)
                .overlay { if !effect.enabled && !row.mixedEnabled { Image(systemName: "line.diagonal") } }
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\\(effect.kind.title) on \\(group.clips.count) clips")
        .accessibilityValue(row.mixedEnabled ? "Mixed" : (effect.enabled ? "Enabled" : "Bypassed"))
    }

    private func remove(_ row: SharedEffect) -> some View {
        Button(role: .destructive) { removing = row } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Remove \\(row.effects[0].kind.title) from \\(group.clips.count) clips")
        .accessibilityIdentifier("effect.shared.remove.\\(row.effects[0].kind.rawValue)")
    }
}
