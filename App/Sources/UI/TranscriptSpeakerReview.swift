import EditorCore
import SwiftUI

/// The timeline player owns the sound. Observe its clock only while auditioning.
struct TranscriptSpeakerReview: View {
    let model: EditorModel
    let document: TranscriptDocument
    @Binding var selection: ClosedRange<Int>?
    @Binding var missingOnly: Bool
    let close: () -> Void
    @State private var end: Time?
    @State private var playedToEnd = false

    var body: some View {
        let count = document.unlabelled.count
        HStack(spacing: 2) {
            Button(action: close) {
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
            Button {
                if end != nil { stop() }
                else if let selection, let span = model.project.timelineRange(of: document.timeline, selection) {
                    model.player.pause()
                    model.player.seek(to: span.start)
                    playedToEnd = false
                    end = span.end
                    model.player.play()
                }
            } label: {
                Image(systemName: end == nil ? "play.fill" : "pause.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel(end == nil ? "Play speaker passage" : "Pause speaker passage")
            .accessibilityValue(playedToEnd ? "Passage finished" : "")
            .disabled(selection == nil)
        }
        .font(.footnote.weight(.semibold))
        .background {
            if let end {
                Color.clear.onReceive(model.player.clock.$time) { time in
                    if self.end == end, time >= end { stop(completed: true) }
                }
                .onReceive(model.player.$isPlaying) { playing in
                    if !playing { self.end = nil }
                }
            }
        }
        .onChange(of: selection) { _, _ in stop() }
        .onDisappear { stop() }
    }

    private func navigate(forward: Bool, reset: Bool) {
        stop()
        selection = document.speakerPassage(from: reset ? nil : selection, forward: forward, missingOnly: missingOnly)
        if let selection { model.editorSeek(document.words[selection.lowerBound].start) }
    }

    private func stop(completed: Bool = false) {
        playedToEnd = completed
        end = nil
        model.player.pause()
    }
}
