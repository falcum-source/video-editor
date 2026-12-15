import EditorCore
import SwiftUI

struct AutoCaptionButton: View {
    @ObservedObject var model: EditorModel
    let showsLabel: Bool
    @State private var presented = false

    var body: some View {
        Button {
            model.player.pause()
            presented = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "captions.bubble")
                if showsLabel { Text("Captions").font(.footnote.weight(.medium)) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Auto captions")
        .disabled(!model.isOpen || model.project.isEmpty || model.isImporting || model.isRecordingVoiceOver)
        .popover(isPresented: $presented) {
            AutoCaptionSheet(model: model, progress: model.captionProgress)
                .frame(idealWidth: 390, idealHeight: 450)
                .presentationCompactAdaptation(.sheet)
        }
    }
}

private struct AutoCaptionSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: CaptionProgress
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var trackID: UUID?
    @State private var selected = "clean"
    @State private var custom: TitleContent?
    @State private var editingStyle = false
    @State private var language = Locale.current.identifier
    @State private var submitting = false
    @State private var cancelling = false
    @State private var error: String?

    private var languages: [String] {
        let options = ["en-US", "en-GB", "es-ES", "es-MX", "de-DE", "fr-FR", "it-IT", "pt-BR",
                       "nl-NL", "ar-SA", "hi-IN", "zh-CN", "ja-JP", "ko-KR"]
        let current = Locale.current.identifier
        return [current] + options.filter { $0 != current.replacingOccurrences(of: "_", with: "-") }
    }

    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private var busy: Bool { submitting || progress.isRunning }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble").foregroundStyle(sky)
                Text("Auto captions").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
                .disabled(busy)
            }
            .padding(.leading, 14)
            .background(Color.white.opacity(0.04))
            Divider()
            if busy {
                transcription
            } else {
                options
            }
        }
        .font(.footnote.weight(.medium))
        .buttonStyle(.plain)
        .tint(sky)
        .background(slate)
        .preferredColorScheme(.dark)
        .presentationBackground(slate)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(450), .large])
        .interactiveDismissDisabled(busy)
        .alert("Captions unavailable", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $editingStyle) {
            TitleStyleSheet(look: style.title, rate: model.project.settings.frameRate) { custom = $0 }
                .presentationDetents([.height(520), .large])
        }
    }

    private var transcription: some View {
        ScrollView {
            VStack(spacing: 16) {
                ProgressView(value: progress.fraction) {
                    Text(cancelling ? "Cancelling…" : "Transcribing timeline audio…")
                } currentValueLabel: {
                    Text(progress.fraction.formatted(.percent))
                }
                Button(role: .cancel) {
                    cancelling = true
                    model.cancelCaptions()
                } label: {
                    Text("Cancel transcription")
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .background(Color.white.opacity(0.07), in: .rect(cornerRadius: 5))
                }
                .disabled(cancelling || !progress.isRunning)
            }
            .padding(20)
        }
    }

    private var options: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Menu {
                    Picker("Track", selection: $trackID) {
                        Text("New captions track").tag(nil as UUID?)
                        ForEach(model.project.tracks) { track in
                            if track.clips.contains(where: { $0.title != nil }) {
                                Text(trackName(track.id)).tag(Optional(track.id)).disabled(track.locked)
                            }
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    field("Track", value: trackName(trackID))
                }
                if trackID == nil {
                    Menu {
                        Picker("Spoken language", selection: $language) {
                            ForEach(languages, id: \.self) { id in
                                Text(languageName(id)).tag(id)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        field("Spoken language", value: languageName(language))
                    }
                }
                HStack {
                    Text("Style").accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 6)
                    Button { editingStyle = true } label: {
                        Label("Customize style", systemImage: "slider.horizontal.3")
                            .foregroundStyle(sky).frame(minHeight: 44).contentShape(Rectangle())
                    }
                }
                presets
                Text(trackID == nil
                     ? "Apple may process timeline audio on its servers when on-device speech recognition is unavailable."
                     : "Update the style and position of all titles on this track. Words and timing stay the same.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            .padding(12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action: submit) {
                Text(trackID == nil ? "Generate captions" : "Apply to track")
                    .font(.subheadline.bold())
                    .foregroundStyle(slate)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(sky, in: .rect(cornerRadius: 5))
            }
            .disabled(!model.isOpen || model.isImporting)
            .padding(.horizontal, 12).padding(.bottom, 10).padding(.top, 6)
            .background(slate)
        }
    }

    private func trackName(_ id: UUID?) -> String {
        guard let id, let index = model.project.tracks.firstIndex(where: { $0.id == id }) else {
            return "New captions track"
        }
        let track = model.project.tracks[index]
        return "\(index + 1) · \(track.name)\(track.locked ? " (locked)" : "")"
    }

    private func languageName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    private func field(_ name: String, value: String) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                                  : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(name).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Text(value).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .foregroundStyle(sky)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 5))
        .contentShape(Rectangle())
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }

    private var presets: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    if let custom {
                        Button { editingStyle = true } label: { sample("Custom", custom, active: true) }
                            .accessibilityLabel("Edit custom style")
                            .accessibilityAddTraits(.isSelected)
                            .id("custom")
                    }
                    ForEach(EditorModel.captionPresets) { preset in
                        let active = custom == nil && selected == preset.id
                        Button {
                            selected = preset.id
                            custom = nil
                        } label: {
                            sample(preset.name, preset.style.title, active: active)
                        }
                        .accessibilityLabel(preset.name)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
            .onChange(of: custom) { _, value in
                if value != nil { reader.scrollTo("custom", anchor: .leading) }
            }
        }
    }

    private func sample(_ name: String, _ look: TitleContent, active: Bool) -> some View {
        VStack(spacing: 0) {
            CaptionSample(look: look, animate: active).frame(height: 76)
            HStack(spacing: 4) {
                Text(name)
                Spacer(minLength: 0)
                if active { Image(systemName: "checkmark").foregroundStyle(sky) }
            }
            .font(.caption.weight(.medium))
            .padding(8)
        }
        .frame(width: typeSize.isAccessibilitySize ? 210 : 134)
        .background(active ? sky.opacity(0.15) : Color.white.opacity(0.06))
        .clipShape(.rect(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(active ? sky : Color.white.opacity(0.1), lineWidth: active ? 2 : 1)
        }
    }

    private var style: CaptionStyle {
        var result = EditorModel.captionPresets.first { $0.id == selected }?.style ?? CaptionStyle()
        if let custom { result.title = custom }
        return result
    }

    private func submit() {
        guard !submitting else { return }
        let style = self.style
        error = nil
        cancelling = false
        submitting = true
        Task { @MainActor in
            let changed: Bool
            if let trackID {
                changed = model.restyleCaptions(trackID: trackID, style: style)
            } else {
                changed = await model.generateCaptions(locale: Locale(identifier: language), style: style)
            }
            submitting = false
            if changed {
                dismiss()
            } else if let message = model.message {
                // The editor's alert cannot present while this sheet is open.
                model.message = nil
                error = message
            }
        }
    }
}
