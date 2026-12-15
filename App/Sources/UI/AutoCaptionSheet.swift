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
        .sheet(isPresented: $presented) {
            AutoCaptionSheet(model: model, progress: model.captionProgress)
        }
    }
}

private struct AutoCaptionSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: CaptionProgress
    @Environment(\.dismiss) private var dismiss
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

    var body: some View {
        NavigationStack {
            Group {
                if submitting || progress.isRunning {
                    VStack(spacing: 20) {
                        ProgressView(value: progress.fraction) {
                            Text(cancelling ? "Cancelling…" : "Transcribing timeline audio…")
                        } currentValueLabel: {
                            Text(progress.fraction.formatted(.percent))
                        }
                        Button("Cancel transcription", role: .cancel) {
                            cancelling = true
                            model.cancelCaptions()
                        }
                        .frame(minHeight: 44)
                        .disabled(cancelling || !progress.isRunning)
                    }
                    .padding(24)
                } else {
                    options
                }
            }
            .navigationTitle("Auto captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(submitting || progress.isRunning)
                }
            }
        }
        .interactiveDismissDisabled(submitting || progress.isRunning)
        .sheet(isPresented: $editingStyle) {
            TitleStyleSheet(look: style.title, rate: model.project.settings.frameRate) { custom = $0 }
        }
    }

    private var options: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Track", selection: $trackID) {
                    Text("New captions track").tag(nil as UUID?)
                    ForEach(model.project.tracks) { track in
                        if track.clips.contains(where: { $0.title != nil }) {
                            let number = model.project.tracks.firstIndex { $0.id == track.id } ?? 0
                            Text("\(number + 1) · \(track.name)\(track.locked ? " (locked)" : "")")
                                .tag(Optional(track.id)).disabled(track.locked)
                        }
                    }
                }
                .frame(minHeight: 44)
                if trackID == nil {
                    LabeledContent("Speech") {
                        Picker("Spoken language", selection: $language) {
                            ForEach(languages, id: \.self) { id in
                                Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                            }
                        }
                        .labelsHidden()
                    }
                    .frame(minHeight: 44)
                    Text("Turn speech into editable titles. Apple may process the timeline audio on its servers if on-device recognition is unavailable.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Update the look and vertical position of every title on this track. Words and timing stay the same.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Style").font(.headline)
                    Spacer()
                    Button("Customize style") { editingStyle = true }.frame(minHeight: 44)
                }
                if let custom { CaptionSample(look: custom, animate: true) }
                CaptionStyles(selected: custom == nil ? selected : nil) { preset in
                    selected = preset.id
                    custom = nil
                }
            }
            .pickerStyle(.menu)
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            VStack {
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
                Button(action: submit) {
                    Text(trackID == nil ? "Generate captions" : "Apply to track")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isOpen || model.isImporting)
            }
            .padding(.horizontal).padding(.vertical, 8)
            .background(.bar)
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
