import EditorCore
import SwiftUI

/// A source passage plays independently of the timeline mix and its playhead.
struct TranscriptSpeakerReview: View {
    let model: EditorModel
    let document: TranscriptDocument
    @Binding var selection: ClosedRange<Int>?
    @Binding var missingOnly: Bool
    let source: UUID?
    let close: () -> Void

    var body: some View {
        let count = document.unlabelled.count
        HStack(spacing: 2) {
            Button {
                model.speakerAudition.stop()
                close()
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel("Close speaker review")
            Button {
                missingOnly.toggle()
                navigate(forward: true, reset: true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: missingOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    Text("\(count) unlabelled").lineLimit(1).minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Studio.sky.opacity(missingOnly ? 0.18 : 0.06), in: .rect(cornerRadius: 5))
            }
            .accessibilityLabel(missingOnly ? "Review all passages" : "Review unlabelled passages")
            .accessibilityValue("\(count) unlabelled")
            .disabled(count == 0 && !missingOnly)
            ForEach([false, true], id: \.self) { forward in
                Button {
                    navigate(forward: forward, reset: false)
                } label: {
                    Image(systemName: forward ? "chevron.down" : "chevron.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel(forward ? "Next speaker passage" : "Previous speaker passage")
                .disabled(missingOnly && count == 0)
            }
            PassageButton(audition: model.speakerAudition, enabled: selection != nil) {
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

    private func navigate(forward: Bool, reset: Bool) {
        model.speakerAudition.stop()
        selection = document.speakerPassage(from: reset ? nil : selection, forward: forward, missingOnly: missingOnly)
        if source == nil, let selection { model.editorSeek(document.words[selection.lowerBound].start) }
    }

    private struct PassageButton: View {
        @ObservedObject var audition: SpeakerAudition
        let enabled: Bool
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
            .accessibilityValue(audition.state == .finished ? "Passage finished" : "")
            .disabled(!enabled && !audition.active)
            .alert("Can’t play passage", isPresented: Binding(get: { error != nil }, set: { shown in
                if !shown, case .failed = audition.state { audition.stop() }
            })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }
}
