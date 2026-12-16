import SwiftUI

struct EffectBrowserToolbar: View {
    @Binding var state: EffectBrowserState
    let selected: Bool
    let width: CGFloat
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let room = width >= 166
        HStack(spacing: 0) {
            if state.search != nil {
                TextField("Find", text: Binding(get: { state.search ?? "" }, set: { state.search = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .submitLabel(.search)
                    .onSubmit { typing = false }
                    .onAppear { typing = true }
                    .padding(.leading, 5)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                    .background(WorkspaceStrip.surface)
                    .accessibilityLabel("Find effects")
                    .accessibilityIdentifier("effect.query")
                if selected && room { previewButton }
                Button {
                    typing = false
                    state.search = nil
                } label: {
                    WorkspaceIcon(symbol: "xmark")
                }
                .accessibilityLabel("Close effect search")
                .accessibilityIdentifier("effect.search.close")
            } else {
                categories(room: room)
                if selected && room {
                    previewButton
                } else if !selected && !typeSize.isAccessibilitySize && width >= 255 {
                    Label("Tap to preview", systemImage: "eye")
                        .font(.caption).foregroundStyle(Studio.muted).lineLimit(1)
                }
                Button { state.search = "" } label: {
                    WorkspaceIcon(symbol: "magnifyingglass")
                }
                .accessibilityLabel("Search all effects")
                .accessibilityIdentifier("effect.search")
                .help("Search by effect or category")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Studio.sky)
        .frame(height: 44)
        .preference(key: ProjectSearchActive.self, value: state.search != nil)
        .onChange(of: selected) { _, _ in typing = false }
    }

    private func categories(room: Bool) -> some View {
        Menu {
            Picker("Effect category", selection: $state.category) {
                ForEach(EffectPreviewCategory.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.inline)
            if selected && !room {
                Toggle("Preview before adding", isOn: $state.previewFirst)
                    .accessibilityIdentifier("effect.previewMode")
            }
        } label: {
            ViewThatFits {
                HStack(spacing: 4) {
                    Text(state.category.rawValue.uppercased()).fixedSize()
                    Image(systemName: "chevron.down")
                }
                .font(.caption2.weight(.semibold))
                HStack(spacing: 3) {
                    Text(state.category.rawValue.components(separatedBy: " ")[0]).fixedSize()
                    Image(systemName: "chevron.down")
                }
                .font(.system(size: 12, weight: .medium))
                Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 16))
            }
            .foregroundStyle(Studio.muted)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Effect category")
        .accessibilityValue(state.category.rawValue)
        .accessibilityIdentifier("effect.category")
        .help(state.category.rawValue)
    }

    private var previewButton: some View {
        Button { state.previewFirst.toggle() } label: {
            WorkspaceIcon(symbol: "eye")
                .foregroundStyle(state.previewFirst ? Studio.sky : Studio.muted)
                .background(state.previewFirst ? Studio.card : .clear)
        }
        .accessibilityLabel("Preview before adding")
        .accessibilityValue(state.previewFirst ? "On" : "Off")
        .accessibilityIdentifier("effect.previewMode")
        .help(state.previewFirst ? "Tap a tile to preview. Turn off for one-tap Add." : "Preview before adding")
    }
}
