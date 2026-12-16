import EditorCore
import SwiftUI

/// A local draft avoids writing every keystroke to the project. Only the
/// explicit Save action edits a caption, without changing a transcript.
struct CaptionDraftEditor: View {
    let model: EditorModel
    let row: CaptionDraft
    @ObservedObject var playback: CaptionReviewPlayback
    let back: () -> Void
    let go: () -> Void
    @State private var text: String
    @State private var problem: String?
    @State private var saving = false

    init(model: EditorModel, row: CaptionDraft, playback: CaptionReviewPlayback, back: @escaping () -> Void, go: @escaping () -> Void) {
        self.model = model
        self.row = row
        self.playback = playback
        self.back = back
        self.go = go
        _text = State(initialValue: row.text)
    }

    var body: some View {
        let changed = text.trimmingCharacters(in: .whitespacesAndNewlines) != row.text
        let stamp = model.project.settings.frameRate.timecode(row.start)
        let reflow = TitleContent.wordRanges(in: text).count != TitleContent.wordRanges(in: row.text).count
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Draft", systemImage: "pencil").foregroundStyle(.orange)
                    Spacer()
                    Text(stamp).monospacedDigit()
                    if let clip = model.project.clip(row.id) {
                        CaptionListenButton(model: model, playback: playback, range: clip.range)
                    }
                }
                if let issue = playback.problem { Text(issue).foregroundStyle(.orange) }
                TextField("Caption wording", text: $text, axis: .vertical)
                    .lineLimit(2...6)
                    .padding(9)
                    .background(.black.opacity(0.35), in: .rect(cornerRadius: 4))
                    .accessibilityIdentifier("captions.draftText")
                    .onChange(of: text) { _, _ in problem = nil }
                if let problem {
                    Text(problem).foregroundStyle(.orange)
                } else {
                    Text(reflow ? "Changing the word count redistributes timing within this line." :
                            "Only this caption changes. Its timing and the saved transcript stay the same.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Cancel", action: back)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    Button {
                        guard !saving else { return }
                        playback.stop()
                        saving = true
                        Task { @MainActor in
                            defer { saving = false }
                            do {
                                try await model.reviewCaption(row, text: text)
                                back()
                            } catch { problem = error.localizedDescription }
                        }
                    } label: {
                        Text(changed ? "Save caption" : "Keep wording")
                            .bold().foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Studio.sky, in: .rect(cornerRadius: 4))
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("captions.confirmDraft")
                }
                if !changed {
                    Button(action: go) {
                        Label("Go to line on timeline", systemImage: "arrow.up.right")
                            .foregroundStyle(Studio.sky)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Closes Auto captions and selects this caption without confirming it.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
        }
        .disabled(saving)
        .scrollDismissesKeyboard(.interactively)
    }
}
