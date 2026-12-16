import EditorCore
import SwiftUI

/// System submenus truncate the longer mood descriptions. Keep the four groups
/// available while the choices scroll, including in a short landscape window.
struct SoundMoodPicker: View {
    let current: SoundMood?
    var channel: String? = nil
    let choose: (SoundMood) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var visible = false
    @State private var group: SoundMood.Group = .muffled

    var body: some View {
        let title = current == nil ? "Sound moods" : "Change mood"
        Button {
            group = current?.group ?? .muffled
            visible = true
        } label: {
            Label(title, systemImage: current?.symbol ?? "waveform")
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(channel.map { "\(title) on \($0)" } ?? title)
        .accessibilityValue(current?.title ?? "\(SoundMood.allCases.count) moods")
        .accessibilityHint(current == nil ? "Adds a mood to the end of the effects." : "Keeps the settings and keyframes.")
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $visible) {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text(title).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button { visible = false } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close sound moods")
                }
                .padding(.leading, 12)
                .background(Studio.header)
                categories
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let channel {
                            Text(channel).font(.caption.bold()).foregroundStyle(Studio.sky)
                                .padding(.horizontal, 12).padding(.top, 8)
                        }
                        if current != nil {
                            Text("Changing the mood keeps its settings and keyframes.")
                                .font(.caption).foregroundStyle(Studio.muted).padding(10)
                        }
                        ForEach(SoundMood.allCases.filter { $0.group == group }, id: \.self) { mood in
                            Divider()
                            option(mood)
                        }
                    }
                }
                .id(group)
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("audio.mood.choices")
            }
            .font(.footnote)
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .background(Studio.panel)
            .frame(idealWidth: 350, idealHeight: typeSize.isAccessibilitySize ? 530 : 424)
            .presentationCompactAdaptation(.sheet)
            .presentationDetents(verticalSize == .compact || typeSize.isAccessibilitySize
                                 ? [.large] : [.height(424), .large])
            .presentationBackground(Studio.panel)
        }
    }

    private var identifier: String {
        if let channel { return current == nil ? "mixer.moods.\(channel)" : "mixer.mood.change.\(channel)" }
        return current == nil ? "audio.moods" : "audio.mood.change"
    }

    private var categories: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(SoundMood.Group.allCases, id: \.self) { category in
                    let selected = category == group
                    Button { group = category } label: {
                        Text(category.title)
                            .fixedSize().padding(.horizontal, 6)
                            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected ? Studio.sky : Studio.muted)
                            .overlay(alignment: .bottom) {
                                if selected { Rectangle().fill(Studio.sky).frame(height: 2) }
                            }
                            .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("audio.mood.group.\(category.rawValue)")
                }
            }
            Menu {
                Picker("Mood group", selection: $group) {
                    ForEach(SoundMood.Group.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(group.title, systemImage: "chevron.up.chevron.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(Studio.sky).contentShape(Rectangle())
            }
            .accessibilityLabel("Mood group")
            .accessibilityValue(group.title)
        }
        .font(.footnote.weight(.semibold))
    }

    private func description(_ mood: SoundMood) -> String {
        guard mood == .earRinging else { return mood.summary }
        if channel != nil { return "Muffled with a high ring. Use Amount keyframes to fade the ring on this channel." }
        return current == nil ? "Muffled with a high ring. Leave 4.5 s after the playhead for the full fade."
                              : "Muffled with a high ring. Add a new mood for the automatic fade."
    }

    private func option(_ mood: SoundMood) -> some View {
        let selected = mood == current
        let detail = description(mood)
        return Button {
            visible = false
            choose(mood)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: mood.symbol).font(.system(size: 16)).frame(width: 20).foregroundStyle(Studio.sky)
                VStack(alignment: .leading, spacing: 3) {
                    Text(mood.title).fontWeight(.semibold)
                    Text(detail).font(.caption).foregroundStyle(Studio.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").foregroundStyle(Studio.sky) }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Studio.card : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(mood.title)
        .accessibilityValue(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("audio.mood.option.\(mood.rawValue)")
        .disabled(selected)
    }
}
