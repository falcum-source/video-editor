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
        let options = document.filterOptions(active: filter)
        let summary = document.reviewSummary(selection, files: model.transcripts.all, rate: model.project.settings.frameRate)
        HStack(spacing: 2) {
            Button {
                model.speakerAudition.stop()
                close()
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel("Close speaker review")
            if options.count == 2 {
                Button {
                    navigate(forward: true, resetTo: filter == .unlabelled ? .all : .unlabelled)
                } label: {
                    filterTitle("\(count) unlabelled")
                }
                .accessibilityLabel(filter == .unlabelled ? "Review all passages" : "Review unlabelled passages")
                .accessibilityValue("\(count) unlabelled")
                .disabled(count == 0 && filter != .unlabelled)
            } else {
                let total = document.runs(filter).count
                let index = document.position(of: selection, in: filter)
                let position = index.map { "\($0)/\(total)" } ?? "\(total)"
                Menu {
                    let groups = options.filter { !$0.isVoice }
                    ForEach(groups, id: \.self) { option in
                        optionButton(option)
                    }
                    if groups.count < options.count {
                        Section("By speaker") {
                            ForEach(options.filter(\.isVoice), id: \.self) { option in
                                optionButton(option)
                            }
                        }
                    }
                } label: {
                    filterTitle("\(position) \(title(filter))")
                }
                .accessibilityLabel("Filter speaker passages")
                .accessibilityValue(title(filter, detailed: true) + (index.map { ", \($0) of \(total)" } ?? ""))
            }
            ForEach([false, true], id: \.self) { forward in
                Button {
                    navigate(forward: forward)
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

    private func title(_ option: TranscriptDocument.ReviewFilter, detailed: Bool = false) -> String {
        switch option {
        case .detected where detailed: return "Detected this session"
        case .unresolved where detailed: return "Unresolved · skip cleared"
        case .overlap where detailed: return "Overlapping word times"
        case .voice(let voice):
            guard let run = document.runs(option).first else { return option.title }
            let name = document.words[run.lowerBound].speakerLabel(in: model.transcripts.all[voice.mediaID])
            guard detailed else { return name }
            let media = model.project.media
            let number = "Speaker \(voice.speaker + 1)"
            let label = name == number ? name : "\(name) · \(number)"
            guard source == nil, let i = media.firstIndex(where: { $0.id == voice.mediaID }) else { return label }
            return "\(label) · \(i + 1). \(media[i].name)"
        default: return option.title
        }
    }

    private func optionButton(_ option: TranscriptDocument.ReviewFilter) -> some View {
        let number = document.runs(option).count
        return Button {
            navigate(forward: true, resetTo: option)
        } label: {
            Label("\(title(option, detailed: true)) (\(number))", systemImage: option == filter ? "checkmark" : "circle")
        }.disabled(number == 0)
    }

    private func filterTitle(_ title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            Text(title).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Studio.sky.opacity(filter == .all ? 0.06 : 0.18), in: .rect(cornerRadius: 5))
    }

    private func navigate(forward: Bool, resetTo option: TranscriptDocument.ReviewFilter? = nil) {
        model.speakerAudition.stop()
        let next = document.speakerPassage(from: option == nil ? selection : nil, forward: forward, filter: option ?? filter)
        if let option { filter = option }
        selection = next
        if source == nil, let next { model.editorSeek(document.words[next.lowerBound].start) }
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
