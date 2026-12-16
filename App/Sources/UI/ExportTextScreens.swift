import EditorCore
import SwiftUI
import UIKit

struct SubtitleExportScreen: View {
    @ObservedObject var model: EditorModel
    let range: ExportRange
    @State private var trackID: UUID?
    @State private var format = SubtitleFormat.srt
    @State private var styled = false
    @State private var speakerVoices = false
    @State private var file: SubtitleFile?
    @State private var failure: String?
    @State private var failed: Preview?
    @State private var attempt = UUID()
    private struct Preview: Equatable {
        let project: Project
        let track: UUID?
        let range: ExportRange
        let format: SubtitleFormat
        let styled: Bool
        let voices: Bool
        let attempt: UUID
    }
    @State private var rendered: (request: Preview, result: SubtitlePreview)?

    var body: some View {
        let tracks = model.subtitleTracks
        let track = CaptionExport.selection(in: tracks, explicit: trackID)
        let canName = format == .webVTT && (track.map { model.hasSubtitleSpeakers(on: $0, range: range) } ?? false)
        let request = Preview(project: model.rootProject, track: track?.id, range: range, format: format,
                              styled: format != .plainText && styled, voices: canName && speakerVoices, attempt: attempt)
        Form {
            Section {
                ExportTextRange(range: range)
                if !tracks.isEmpty {
                    Picker("Track", selection: Binding(get: { track?.id }, set: { trackID = $0 })) {
                        if track == nil { Text("Choose a track").tag(nil as UUID?) }
                        ForEach(tracks) { option in
                            Text(option.hidden ? "\(option.name) (hidden)" : option.name).tag(Optional(option.id))
                        }
                    }
                    if track?.hidden == true {
                        Text("This file includes text hidden on the timeline. Check the preview before sharing.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    Menu {
                        Picker("Format", selection: $format) {
                            ForEach(SubtitleFormat.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        LabeledContent("Format", value: format.title)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Subtitle format")
                    .accessibilityValue(format.title)
                    .accessibilityIdentifier("subtitle.format")
                    if format != .plainText {
                        Toggle("Keep styling", isOn: $styled)
                    }
                    if format == .webVTT {
                        Toggle("Include speaker names", isOn: $speakerVoices)
                            .disabled(!canName)
                            .accessibilityHint(canName ? "Uses numbered labels for unnamed or conflicting speakers."
                                               : "Assign a speaker to a caption in this range first.")
                            .accessibilityIdentifier("subtitle.speakers")
                    }
                } else {
                    Text("Add captions or a title to the timeline to export subtitles.")
                        .foregroundStyle(.secondary)
                }
            }
            if track != nil, let rendered, rendered.request == request {
                output(rendered.result)
            } else if failed == request {
                Label("Couldn’t prepare subtitles", systemImage: "exclamationmark.triangle")
                Button("Try again") { attempt = UUID() }
            } else if track != nil {
                ProgressView("Preparing subtitles")
            }
        }
        // Checking names reads saved transcripts. Do it once when the request
        // changes, then revalidate at the actual copy/share action.
        .task(id: request) {
            guard !Task.isCancelled else { return }
            failed = nil
            guard let id = request.track else { rendered = nil; return }
            let job = model.subtitleRequest(format: request.format, track: id, keepStyling: request.styled,
                                            range: request.range, speakerVoices: request.voices)
            do {
                let result = try await job.prepare()
                guard !Task.isCancelled else { return }
                rendered = (request, result.checked())
            } catch {
                guard !Task.isCancelled else { return }
                failed = request
            }
        }
        .environment(\.defaultMinListRowHeight, 44)
        .onChange(of: track?.id) { _, _ in speakerVoices = false }
        .onChange(of: format) { _, _ in speakerVoices = false }
        .navigationTitle("Subtitles")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $file) { item in SubtitleShareSheet(url: item.url) }
        .alert("Couldn’t export subtitles", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    @ViewBuilder
    private func output(_ result: SubtitlePreview) -> some View {
        let text = result.text
        if !result.hasCues {
            Text("No words on this track in the export range. Choose another track or change Include on the Export screen.")
                .foregroundStyle(.secondary)
        } else {
            Section {
                Button {
                    do {
                        let url = try model.exportSubtitles(preview: result, format: format)
                        file = SubtitleFile(url: url)
                    } catch { failure = error.localizedDescription }
                } label: {
                    Label("Share or save .\(format.fileExtension)", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
                ExportTextCopyButton(text: text, label: "Copy subtitles", refresh: result.checkedText)
            }
            Section("Preview") {
                Text(verbatim: String(text.prefix(1200)))
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(14, reservesSpace: false)
                    .accessibilityIdentifier("subtitle.preview")
            }
        }
    }
}

private struct SubtitleFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct SubtitleShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { [url] _, _, _, _ in CaptionExport.finishSharing(url) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ChapterExportScreen: View {
    @ObservedObject var model: EditorModel
    let range: ExportRange

    var body: some View {
        let result = model.youTubeChapters(range: range)
        Form {
            Section {
                ExportTextRange(range: range)
                if !result.text.isEmpty {
                    ExportTextCopyButton(text: result.text, label: "Copy chapters")
                    Text(verbatim: result.text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("chapters.preview")
                }
            } header: {
                Text("Video description")
            } footer: {
                if !result.text.isEmpty { Text("Paste these lines into your YouTube video description.") }
            }
            if !result.warnings.isEmpty {
                Section("Chapter checks") {
                    ForEach(result.warnings.indices, id: \.self) { i in
                        Label {
                            Text(result.warnings[i].message)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        .font(.footnote)
                    }
                }
            }
        }
        .navigationTitle("YouTube chapters")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ExportTextRange: View {
    let range: ExportRange

    var body: some View {
        switch range {
        case .whole: LabeledContent("Range", value: "Whole timeline")
        case .clip: LabeledContent("Range", value: "Selected clip’s time span")
        case .range: LabeledContent("Range", value: "In to Out")
        }
    }
}

private struct ExportTextCopyButton: View {
    let text: String
    let label: String
    var refresh: (() -> String)? = nil
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = refresh?() ?? text
            copied = true
        } label: {
            Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc")
                .frame(minHeight: 44)
        }
        .onChange(of: text) { _, _ in copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }
}
