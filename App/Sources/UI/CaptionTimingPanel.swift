import EditorCore
import SwiftUI

struct CaptionTimingPanel: View {
    @ObservedObject var model: EditorModel
    let trackID: UUID
    let back: () -> Void
    let done: () -> Void
    @State private var mode = CaptionMode.shortPhrases
    @State private var words = 3
    @State private var characters = 32
    @State private var preview: CaptionTimingPreview?
    @State private var confirmation: CaptionTimingPreview?
    @State private var error: String?

    private var request: CaptionTimingPreview.Request {
        var style = CaptionStyle().withMode(mode)
        if mode == .shortPhrases { style.maxWordsPerCaption = words }
        if mode == .lines { style.maxCharactersPerLine = characters }
        return .init(project: model.project, trackID: trackID, style: style)
    }

    var body: some View {
        let input = request
        let track = input.project.track(trackID)
        VStack(spacing: 0) {
            HStack {
                Button(action: back) {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44)
                }.accessibilityLabel("Back to caption styles")
                Text(track?.name ?? "Captions").lineLimit(1)
                Spacer()
                Menu {
                    ForEach(CaptionMode.allCases) { choice in
                        Button(choice.title) { mode = choice }
                    }
                } label: {
                    HStack {
                        Text(mode.title)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }.foregroundStyle(Studio.sky).frame(minHeight: 44)
                }.accessibilityLabel("Caption grouping").accessibilityValue(mode.title)
            }
            .padding(.trailing, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if mode == .shortPhrases {
                        Stepper("Up to \(words) words", value: $words, in: 2...12).frame(minHeight: 44)
                    } else if mode == .lines {
                        Stepper("\(characters) characters per line", value: $characters, in: 12...72)
                            .frame(minHeight: 44)
                    }
                    if let preview, preview.request == input {
                        if let issue = preview.issue {
                            Text(issue).foregroundStyle(.orange).accessibilityIdentifier("captions.timingWarning")
                        } else {
                            result(preview, count: track?.clips.count ?? 0)
                        }
                    } else {
                        ProgressView("Checking captions…")
                    }
                    if let error { Text(error).foregroundStyle(.orange) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
            Button {
                guard let preview, preview.issue == nil, preview.request == request else { return }
                confirmation = preview
            } label: {
                Text("Review changes").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(StudioButton(emphasized: true))
            .disabled(preview?.request != input || preview?.issue != nil || !model.isOpen || model.isImporting)
            .padding(.horizontal, 12).padding(.bottom, 10)
            .confirmationDialog("Replace all caption clips on this track?",
                                isPresented: Binding(get: { confirmation != nil },
                                                     set: { if !$0 { confirmation = nil } }),
                                titleVisibility: .visible, presenting: confirmation) { reviewed in
                Button("Replace captions", role: .destructive) { apply(reviewed) }
                Button("Cancel", role: .cancel) {}
            } message: { reviewed in
                Text("Creates \(reviewed.lines.count) captions. Keeps the words and the first word’s look and position in each caption. Manual cuts, line breaks and emphasis are rebuilt. Undo restores the original clips.")
            }
        }
        .task(id: input) {
            error = nil
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let checked = await Task.detached { CaptionTimingPreview(input) }.value
            if !Task.isCancelled { preview = checked }
        }
    }

    private func result(_ preview: CaptionTimingPreview, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(count) → \(preview.lines.count) captions").font(.subheadline.bold())
            ForEach(Array(preview.lines.prefix(4).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(line.range.start.seconds, specifier: "%.2f") s")
                        .foregroundStyle(Studio.sky).monospacedDigit()
                    Text(line.text)
                }
            }
            if preview.lines.count > 4 { Text("+ \(preview.lines.count - 4) more").foregroundStyle(.secondary) }
            if preview.estimated > 0 {
                Text("Timing will be estimated for \(preview.estimated) captions without matching word times.")
                    .foregroundStyle(.orange)
            }
            Text("Each new caption takes its first word’s look and position. Manual breaks and emphasis will change.")
                .foregroundStyle(.secondary)
        }
    }

    private func apply(_ reviewed: CaptionTimingPreview) {
        guard reviewed.request == request, model.isOpen, !model.isImporting else {
            error = "The track changed. Check the preview again."
            return
        }
        model.player.pause()
        if model.resegmentCaptions(trackID: trackID, style: reviewed.request.style, keepLooks: true) {
            done()
        } else {
            error = model.message ?? "Couldn’t regroup these captions."
            model.message = nil
        }
    }
}
