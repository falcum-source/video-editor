import EditorCore
import SwiftUI

/// A source passage plays independently of the timeline mix and its playhead.
struct TranscriptSpeakerReview: View {
    let model: EditorModel
    let document: TranscriptDocument
    @Binding var selection: ClosedRange<Int>?
    @Binding var filter: TranscriptDocument.ReviewFilter
    let source: UUID?
    let close: () -> Void

    var body: some View {
        let count = document.unlabelled.count
        let summary = document.reviewSummary(selection, files: model.transcripts.all, rate: model.project.settings.frameRate)
        HStack(spacing: 2) {
            Button {
                model.speakerAudition.stop()
                close()
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel("Close speaker review")
            if document.detected.isEmpty && !document.separatesCleared {
                Button {
                    filter = filter == .unlabelled ? .all : .unlabelled
                    navigate(forward: true, reset: true)
                } label: {
                    filterTitle("\(count) unlabelled")
                }
                .accessibilityLabel(filter == .unlabelled ? "Review all passages" : "Review unlabelled passages")
                .accessibilityValue("\(count) unlabelled")
                .disabled(count == 0 && filter != .unlabelled)
            } else {
                Menu {
                    let options = TranscriptDocument.ReviewFilter.allCases.filter {
                        ($0 != .unresolved || document.separatesCleared) && ($0 != .detected || !document.detected.isEmpty)
                    }
                    ForEach(options, id: \.self) { option in
                        let number = document.runs(option).count
                        Button {
                            filter = option
                            navigate(forward: true, reset: true)
                        } label: {
                            let name = option == .detected ? "Detected this session"
                                : option == .unresolved ? "Unresolved · skip cleared" : option.title
                            Label("\(name) (\(number))", systemImage: option == filter ? "checkmark" : "circle")
                        }.disabled(number == 0)
                    }
                } label: {
                    filterTitle("\(document.runs(filter).count) \(filter.title)")
                }
                .accessibilityLabel("Filter speaker passages")
                .accessibilityValue(filter.title)
            }
            ForEach([false, true], id: \.self) { forward in
                Button {
                    navigate(forward: forward, reset: false)
                } label: {
                    Image(systemName: forward ? "chevron.down" : "chevron.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel(forward ? "Next speaker passage" : "Previous speaker passage")
                .accessibilityValue(summary)
                .disabled(document.runs(filter).isEmpty)
            }
            PassageButton(audition: model.speakerAudition, enabled: selection != nil, summary: summary) {
                guard let selection else { return }
                model.speakerAudition.start(model: model, source: source, timeline: document.timeline,
                                            selection: selection)
            }
        }
        .font(.footnote.weight(.semibold))
        .onChange(of: selection) { _, _ in model.speakerAudition.stop() }
        .onChange(of: document.id) { _, _ in model.speakerAudition.stop() }
        .onChange(of: source) { _, _ in model.speakerAudition.stop() }
        .onDisappear { model.speakerAudition.stop() }
    }

    private func filterTitle(_ title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            Text(title).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Studio.sky.opacity(filter == .all ? 0.06 : 0.18), in: .rect(cornerRadius: 5))
    }

    private func navigate(forward: Bool, reset: Bool) {
        model.speakerAudition.stop()
        selection = document.speakerPassage(from: reset ? nil : selection, forward: forward, filter: filter)
        if source == nil, let selection { model.editorSeek(document.words[selection.lowerBound].start) }
    }

    private struct PassageButton: View {
        @ObservedObject var audition: SpeakerAudition
        let enabled: Bool
        let summary: String
        let play: () -> Void

        var body: some View {
            let error: String? = {
                if case .failed(let message) = audition.state { return message }
                return nil
            }()
            Button {
                if audition.active { audition.stop() }
                else { play() }
            } label: {
                ZStack {
                    if audition.state == .preparing { ProgressView() }
                    else { Image(systemName: audition.active ? "pause.fill" : "play.fill") }
                }.frame(width: 44, height: 44)
            }
            .accessibilityLabel(audition.active ? "Pause speaker passage" : "Play speaker passage")
            .accessibilityHint("Plays only the selected recording’s microphone tracks.")
            .accessibilityValue(audition.state == .finished ? "Passage finished" : summary)
            .disabled(!enabled && !audition.active)
            .alert("Can’t play passage", isPresented: Binding(get: { error != nil }, set: { shown in
                if !shown, case .failed = audition.state { audition.stop() }
            })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }
}
