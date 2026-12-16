import EditorCore
import SwiftUI

/// A source passage plays independently of the timeline mix and its playhead.
struct TranscriptSpeakerReview: View {
    let model: EditorModel
    let document: TranscriptDocument
    @Binding var selection: ClosedRange<Int>?
    @Binding var filter: TranscriptDocument.ReviewFilter
    let source: UUID?
    let stacked: Bool
    let close: () -> Void
    @State private var pinned: SpeakerExample?
    @State private var previous: SpeakerExample?
    private enum Slot { case selection, pinned, previous }
    @State private var playing = Slot.selection
    @State private var issue: String?
    @State private var soloToken: UUID? = UUID()
    private struct Search: Equatable, Sendable {
        let documentID: UUID
        let source: UUID?
        let selection: ClosedRange<Int>
        let detected: [ClosedRange<Int>]
    }
    @State private var found: (search: Search, choices: [SpeakerExample])?

    private var search: Search? {
        guard let selection, document.position(of: selection, in: .all) != nil else { return nil }
        return Search(documentID: document.id, source: source, selection: selection, detected: document.detected)
    }

    private var choices: [SpeakerExample] {
        guard let found, found.search == search else { return [] }
        return found.choices.filter { $0 != pinned }
    }

    private func example(_ run: ClosedRange<Int>?) -> SpeakerExample? {
        SpeakerExample(run, in: document, files: model.transcripts.all,
                       inferred: model.transcripts.inferredSpeakerWords)
    }

    private var currentExample: SpeakerExample? {
        guard let pinned, pinned.canCompare(selection, in: document),
              pinned == example(pinned.run) else { return nil }
        return pinned
    }

    private func alternate(for reference: SpeakerExample?) -> SpeakerExample? {
        guard let reference, let previous,
              previous.canPair(with: reference, selection: selection, in: document),
              previous == example(previous.run) else { return nil }
        return previous
    }

    private func playback(_ reference: SpeakerExample, slot: Slot, paired: Bool) -> some View {
        let word = document.words[reference.run.lowerBound]
        let name = word.speakerLabel(in: model.transcripts.all[word.mediaID])
        let rate = model.project.settings.frameRate
        let summary = document.reviewSummary(reference.run, files: model.transcripts.all, rate: rate)
        let prefix = paired ? (slot == .previous ? "B" : "A") : "Example"
        return PassageButton(audition: model.speakerAudition, enabled: true, summary: summary,
                             example: prefix + " · " + name, time: rate.timecode(word.start),
                             slot: slot, playing: $playing) {
            let current = currentExample
            guard reference == (slot == .previous ? alternate(for: current) : current) else { return }
            preview(reference.run)
        }
    }

    var body: some View {
        let reference = currentExample
        let second = alternate(for: reference)
        VStack(spacing: 2) {
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
            layout {
                header
                controls(reference)
            }
            soloControl
            if let reference {
                HStack(spacing: 2) {
                    let pair = stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
                    pair {
                        playback(reference, slot: .pinned, paired: second != nil)
                        if let second { playback(second, slot: .previous, paired: true) }
                    }
                    if !choices.isEmpty { examplesMenu(switching: true) }
                }
            }
        }
        .font(.footnote.weight(.semibold))
        .task(id: search) {
            guard let search else { found = nil; return }
            let files = model.transcripts.all, inferred = model.transcripts.inferredSpeakerWords
            let root = model.rootProject, doc = document
            let task = Task.detached(priority: .userInitiated) {
                SpeakerExample.choices(for: search.selection, in: doc, files: files, inferred: inferred, root: root)
            }
            let choices = await withTaskCancellationHandler {
                await task.value
            } onCancel: { task.cancel() }
            guard !Task.isCancelled, self.search == search else { return }
            found = (search, choices)
        }
        .alert("Can’t pin voice example", isPresented: Binding(
            get: { issue != nil }, set: { if !$0 { issue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(issue ?? "") }
        .onChange(of: selection) { _, _ in soloToken = UUID(); issue = nil; model.speakerAudition.stop() }
        .onChange(of: second) { _, value in
            if value == nil {
                if playing == .previous { model.speakerAudition.stop(); playing = .selection }
                previous = nil
            }
        }
        .onChange(of: reference) { _, value in
            if value == nil { clearExample() }
        }
        .onChange(of: document.id) { _, _ in soloToken = UUID(); found = nil; issue = nil; clearExample() }
        .onChange(of: source) { _, _ in soloToken = UUID(); found = nil; issue = nil; clearExample() }
        .onAppear { if soloToken == nil { soloToken = UUID() } }
        .onDisappear { soloToken = nil; found = nil; issue = nil; clearExample() }
    }

    private func pin(_ choice: SpeakerExample) {
        model.speakerAudition.stop()
        guard choice == example(choice.run), choice.canCompare(selection, in: document) else {
            issue = SpeakerExample.Restriction.stale.rawValue
            return
        }
        do {
            try model.speakerAudition.checkExample(model: model, source: source,
                                                    timeline: document.timeline, selection: choice.run)
            playing = .selection
            previous = [currentExample, previous].compactMap { $0 }.first {
                $0.canPair(with: choice, selection: selection, in: document)
            }
            pinned = choice
        } catch {
            issue = error.localizedDescription
        }
    }

    private func examplesMenu(switching: Bool, selected: SpeakerExample? = nil, reason: SpeakerExample.Restriction? = nil) -> some View {
        let request = search
        return Menu {
            if let selected {
                Button("Pin selected passage") {
                    guard request?.selection == selection else { return }
                    pin(selected)
                }
            }
            if !choices.isEmpty {
                Section("Compare within this recording") {
                    ForEach(choices, id: \.voice) { choice in
                        let word = document.words[choice.run.lowerBound]
                        let name = word.speakerLabel(in: model.transcripts.all[word.mediaID])
                        let time = model.project.settings.frameRate.timecode(word.start)
                        Button(name + " · " + time) {
                            guard request == found?.search, request?.selection == selection else {
                                issue = SpeakerExample.Restriction.stale.rawValue
                                return
                            }
                            pin(choice)
                        }
                    }
                }
            }
            if let reason {
                Button("Why can’t I pin this?") {
                    model.speakerAudition.stop()
                    issue = reason.rawValue
                }
            }
        } label: {
            if selected != nil { exampleLabel("pin.circle", text: "Pin or compare") }
            else { exampleLabel(switching ? "arrow.triangle.2.circlepath" : "waveform", text: switching ? nil : "Compare") }
        }
        .accessibilityLabel(selected != nil ? "Pin voice example" : (switching ? "Switch voice example" : "Choose voice example"))
        .accessibilityHint("Pins a labelled passage without changing the selected words or assigning a speaker.")
    }

    private func clearExample() {
        model.speakerAudition.stop()
        pinned = nil
        previous = nil
        playing = .selection
    }

    private func preview(_ run: ClosedRange<Int>) {
        model.speakerAudition.start(model: model, source: source, timeline: document.timeline, selection: run)
    }

    /// A menu can stay open across an edit. Reject a stale tap even when the
    /// selected indices survive a new transcript, a relink or a different cut.
    @ViewBuilder private var soloControl: some View {
        if let run = selection, document.words.indices.contains(run.lowerBound),
           document.words.indices.contains(run.upperBound),
           let token = soloToken {
            let id = document.words[run.lowerBound].mediaID
            if id == document.words[run.upperBound].mediaID,
               let tracks = model.speakerPlaybackTracks(for: id) {
                SoloMenu(audition: model.speakerAudition, tracks: tracks.choices) { choice in
                    guard token == soloToken, selection == run,
                          model.speakerPlaybackTracks(for: id) == tracks else {
                        model.speakerAudition.stop()
                        return
                    }
                    playing = .selection
                    model.speakerAudition.start(model: model, source: source, timeline: document.timeline,
                                                selection: run, solo: choice)
                }
                .onReceive(model.speakerPlaybackChanges) { _ in soloToken = UUID() }
            }
        }
    }

    private struct SoloMenu: View {
        @ObservedObject var audition: SpeakerAudition
        let tracks: [SpeakerPassage.Solo]
        let play: (SpeakerPassage.Solo) -> Void

        var body: some View {
            let label = audition.solo.map { "Solo · " + $0.label } ?? "Play one track"
            Menu {
                Section("This passage only") {
                    ForEach(tracks, id: \.stream.index) { choice in
                        Button { play(choice) } label: { Label(choice.stream.label, systemImage: "play.fill") }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "headphones")
                    Text(label).lineLimit(2).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Studio.sky.opacity(audition.solo == nil ? 0.06 : 0.18), in: .rect(cornerRadius: 5))
            }
            .accessibilityLabel("Play one track")
            .accessibilityValue(audition.solo.map { "Solo · " + $0.label } ?? "Saved tracks")
            .accessibilityHint("Plays the selection once on a saved track. Keeps all microphone choices.")
        }
    }

    private var header: some View {
        let count = document.unlabelled.count
        let options = document.filterOptions(active: filter)
        return HStack(spacing: 2) {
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
        }
    }

    @ViewBuilder
    private func exampleLabel(_ icon: String, text: String?) -> some View {
        let image = Image(systemName: icon).frame(width: 44, height: 44)
        if stacked, let text {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    image
                    Text(text)
                }.fixedSize()
                image
            }
        } else {
            image
        }
    }

    private func controls(_ reference: SpeakerExample?) -> some View {
        let summary = document.reviewSummary(selection, files: model.transcripts.all, rate: model.project.settings.frameRate)
        let selected = SpeakerExample.review(selection, in: document, files: model.transcripts.all,
                                             inferred: model.transcripts.inferredSpeakerWords)
        return HStack(spacing: 2) {
            if reference != nil {
                Button { clearExample() } label: { exampleLabel("pin.slash", text: "Unpin") }
                    .accessibilityLabel("Remove voice example")
                    .accessibilityHint("Stops playback and clears all pinned examples.")
            } else if case .success(let choice) = selected {
                examplesMenu(switching: false, selected: choice)
            } else if case .failure(let reason) = selected {
                if !choices.isEmpty {
                    examplesMenu(switching: false, reason: reason)
                } else {
                    Button {
                        model.speakerAudition.stop()
                        issue = reason.rawValue
                    } label: { exampleLabel("questionmark.circle", text: "Why?") }
                    .accessibilityLabel("Why can’t I pin this?")
                    .accessibilityHint(reason.rawValue)
                }
            }
            if stacked { Spacer(minLength: 0) }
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
            PassageButton(audition: model.speakerAudition, enabled: selection != nil, summary: summary,
                          example: nil, time: nil, slot: .selection, playing: $playing) {
                if let selection { preview(selection) }
            }
        }
    }

    private func title(_ option: TranscriptDocument.ReviewFilter, detailed: Bool = false) -> String {
        switch option {
        case .detected where detailed: return "Needs confirmation"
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
        let example: String?
        let time: String?
        let slot: Slot
        @Binding var playing: Slot
        let play: () -> Void

        var body: some View {
            let isExample = example != nil
            let current = slot == playing
            let active = current && audition.active
            let error: String? = {
                if current, case .failed(let message) = audition.state { return message }
                return nil
            }()
            let status: String = {
                if active, !isExample, let solo = audition.solo { return "Solo · " + solo.label + ". " + summary }
                if current, audition.state == .finished { return isExample ? "Example finished" : "Passage finished" }
                return summary
            }()
            Button {
                if active { audition.stop() }
                else {
                    playing = slot
                    play()
                }
            } label: {
                HStack(spacing: 4) {
                    ZStack {
                        if current, audition.state == .preparing { ProgressView() }
                        else { Image(systemName: active ? "pause.fill" : "play.fill") }
                    }.frame(width: 44, height: 44)
                    if let example, let time {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Text(example).fixedSize()
                                Spacer(minLength: 0)
                                Text(time).font(.caption.monospacedDigit()).fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(example).lineLimit(2)
                                Text(time).font(.caption.monospacedDigit()).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.trailing, 8)
                    }
                }
                .background(Studio.sky.opacity(isExample ? 0.10 : 0), in: .rect(cornerRadius: 5))
            }
            .accessibilityLabel(slot == .previous ? (active ? "Stop previous voice example" : "Play previous voice example")
                                          : isExample ? (active ? "Stop voice example" : "Play voice example")
                                          : (active ? "Pause speaker passage" : "Play speaker passage"))
            .accessibilityHint(isExample ? "Leaves the selection unchanged." : "Plays only the selected recording’s microphone tracks.")
            .accessibilityValue(status)
            .disabled(!enabled && !active)
            .alert("Can’t play passage", isPresented: Binding(get: { error != nil }, set: { shown in
                if !shown, case .failed = audition.state { audition.stop() }
            })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }
}
