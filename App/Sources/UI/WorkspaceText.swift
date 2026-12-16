import Combine
import EditorCore
import Foundation
import SwiftUI

struct WorkspaceCaptions: View {
    let model: EditorModel

    var body: some View {
        WorkspaceText(model: model, captions: true).id(ObjectIdentifier(model))
    }
}

struct WorkspaceTranscript: View {
    let model: EditorModel

    var body: some View {
        WorkspaceText(model: model, captions: false).id(ObjectIdentifier(model))
    }
}

enum WorkspaceTextLayout {
    // The keyboard may shorten the pane while someone is still typing.
    // Keep the same field mounted until they dismiss it.
    static func offersSearch(size: CGSize, focused: Bool) -> Bool {
        size.width >= 176 && size.height >= (focused ? 44 : 98)
    }
}

/// Only navigation lives in the dock. The original dialogs own permission, progress,
/// cancellation, speaker review and all confirmation steps, even if a pane moves.
private struct WorkspaceText: View {
    @ObservedObject var model: EditorModel
    let captions: Bool
    @State private var revision = UUID()
    @State private var index: WorkspaceTextIndex?
    @State private var rows: [WorkspaceTextIndex.Row] = []
    @State private var query = ""
    @State private var found: Search?
    @State private var selected: WorkspaceTextIndex.Row?
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct Search: Equatable {
        let revision: UUID?
        let query: String
    }

    private var search: Search {
        Search(revision: index == nil ? nil : revision, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var prefix: String { captions ? "workspace.captions" : "workspace.transcript" }
    private var action: String { captions ? "Open Auto captions" : "Open transcript" }
    private var blocked: Bool {
        !model.isOpen || model.isDragging || model.isImporting || model.isRecordingVoiceOver ||
        model.pendingVoiceOvers > 0 || model.exporter.isExporting
    }

    var body: some View {
        GeometryReader { area in
            if !WorkspaceTextLayout.offersSearch(size: area.size, focused: focused) {
                openButton(label: area.size.width >= 172)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if index?.isEmpty == true {
                        ScrollView {
                            VStack(spacing: 4) {
                                openButton(label: true)
                                Text(captions ? "No caption clips" : "No timeline words")
                                    .font(.caption).foregroundStyle(Studio.muted)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        toolbar
                        Divider()
                        results
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .tint(Studio.sky)
        .background(WorkspaceStrip.surface)
        // History publishes at the start and end of a drag, too. Invalidate once,
        // take no snapshots during the gesture and never subscribe to player time.
        .onReceive(model.editorTimelineChanges) { _ in
            if !model.isDragging || index != nil { invalidate() }
        }
        .onReceive(model.$timelinePath.dropFirst()) { _ in
            query = ""
            invalidate()
        }
        .onReceive(model.transcripts.$all.dropFirst()) { _ in
            if !captions { invalidate() }
        }
        .task(id: revision) {
            let request = revision
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, !model.isDragging, request == revision else { return }
            let next = await WorkspaceTextIndex.make(project: model.project,
                                                     files: captions ? nil : model.transcripts.all)
            guard !Task.isCancelled, !model.isDragging, request == revision else { return }
            index = next
        }
        .task(id: search) {
            let request = search
            guard let index, !index.isEmpty else { return }
            if !request.query.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled, request == search else { return }
            let next = await index.results(for: request.query)
            guard !Task.isCancelled, request == search else { return }
            rows = next
            found = request
        }
        .onChange(of: model.selection) { _, clip in
            focused = false
            if selected?.clip != clip { selected = nil }
        }
        .onDisappear { focused = false }
    }

    private func invalidate() {
        revision = UUID()
        index = nil
        found = nil
        rows = []
        selected = nil
    }

    private func openButton(label: Bool) -> some View {
        Button {
            guard !blocked else { return }
            focused = false
            model.player.pause()
            _ = model.requestInterface(captions ? "text.captions" : "transcript.transcribe", nil)
        } label: {
            ViewThatFits(in: .horizontal) {
                if label {
                    Label(action, systemImage: captions ? "captions.bubble" : "text.quote")
                        .font(.footnote.weight(.semibold)).fixedSize()
                    Text("Open").font(.footnote.weight(.semibold)).fixedSize()
                }
                Image(systemName: captions ? "captions.bubble" : "text.quote")
                    .font(.system(size: 18, weight: .semibold))
            }
            .foregroundStyle(Studio.sky)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(action)
        .accessibilityIdentifier(prefix + ".open")
        .disabled(blocked || (captions && model.project.isEmpty))
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            TextField(captions ? "Find captions" : "Find words", text: $query)
                .font(.footnote)
                .focused($focused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { focused = false }
                .padding(.leading, 8)
                .frame(minHeight: 44)
                .accessibilityLabel(captions ? "Find captions" : "Find words")
                .accessibilityIdentifier(prefix + ".search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18)).foregroundStyle(Studio.muted).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Clear search")
            }
            openButton(label: false)
        }
        .background(Studio.canvas)
    }

    @ViewBuilder private var results: some View {
        if found != search {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            Text("No matches").font(.caption).foregroundStyle(Studio.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        result(row)
                        Divider()
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .id(query)
        }
    }

    private func metadata(_ row: WorkspaceTextIndex.Row) -> some View {
        let stamp = Text(row.timecode).monospacedDigit().foregroundStyle(Studio.sky)
        let detail = HStack(spacing: 5) {
            if row.hidden { Image(systemName: "eye.slash") }
            if row.locked { Image(systemName: "lock") }
            if !row.detail.isEmpty { Text(row.detail).lineLimit(typeSize.isAccessibilitySize ? nil : 1) }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                stamp
                detail
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                stamp.lineLimit(1).minimumScaleFactor(0.65)
                detail
            }
        }
        .font(.caption2)
        .foregroundStyle(Studio.muted)
    }

    private func result(_ row: WorkspaceTextIndex.Row) -> some View {
        let active = model.selection == row.clip && (captions || selected?.id == row.id)
        let request = search
        return Button {
            guard !blocked, found == request, request == search, model.project.clip(row.clip) != nil else { return }
            focused = false
            model.player.pause()
            model.select(row.clip)
            model.editorSeek(row.start)
            selected = row
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                metadata(row)
                Text(row.text).lineLimit(typeSize.isAccessibilitySize ? nil : 3).font(.footnote)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(active ? Studio.sky.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityLabel([row.timecode, row.detail, row.hidden ? "Hidden" : "", row.locked ? "Locked" : "", row.text]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier(prefix + ".row." + row.id)
        .accessibilityHint("Selects the clip and moves the playhead here.")
        .accessibilityAddTraits(active ? .isSelected : [])
        .disabled(blocked)
    }
}

/// Cache small navigation entries, never full projects or media. Nonisolated async
/// work runs on the generic executor and inherits SwiftUI task cancellation.
struct WorkspaceTextIndex: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let clip: UUID
        let start: Time
        let timecode: String
        let detail: String
        let text: String
        var hidden = false
        var locked = false
    }

    private let rate: FrameRate
    private let titles: [Row]
    private let words: [TimelineWord]
    private let names: [UUID: [String]]
    var isEmpty: Bool { titles.isEmpty && words.isEmpty }

    static func make(project: Project, files: [UUID: Transcript]?) async -> Self {
        let rate = project.settings.frameRate
        if let files {
            return Self(rate: rate, titles: [], words: TimelineSpeech.words(project, files: files),
                        names: files.mapValues(\.speakers))
        }
        var titles: [Row] = []
        for track in project.captionTracks {
            for clip in track.clips {
                guard !Task.isCancelled, let title = clip.title else { continue }
                let text = title.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                titles.append(Row(id: clip.id.uuidString, clip: clip.id, start: clip.start,
                                  timecode: rate.timecode(clip.start), detail: track.name,
                                  text: text.isEmpty ? "Empty caption" : text,
                                  hidden: track.hidden || !clip.isEnabled, locked: track.locked))
            }
        }
        titles.sort { $0.start < $1.start }
        return Self(rate: rate, titles: titles, words: [], names: [:])
    }

    func results(for query: String) async -> [Row] {
        if words.isEmpty {
            return query.isEmpty ? titles : titles.filter {
                !Task.isCancelled && $0.text.localizedStandardContains(query)
            }
        }
        if !query.isEmpty {
            // Use the full timeline, not individual display rows. A phrase can
            // straddle a line break, cut or change of speaker.
            return TranscriptSearch.matches(query, in: words.map(\.text)).compactMap { run in
                Task.isCancelled ? nil : passage(run)
            }
        }
        var rows: [Row] = []
        var first = 0
        for i in words.indices.dropFirst() {
            if Task.isCancelled { return [] }
            let previous = words[i - 1], word = words[i]
            if i - first >= 10 || previous.clipID != word.clipID || previous.speaker != word.speaker ||
                word.start - previous.end >= Time(seconds: 1) {
                rows.append(passage(first...(i - 1)))
                first = i
            }
        }
        rows.append(passage(first...(words.count - 1)))
        return rows
    }

    private func passage(_ run: ClosedRange<Int>) -> Row {
        let word = words[run.lowerBound]
        var label = ""
        if let speaker = word.speaker, (0..<64).contains(speaker),
           words[run].allSatisfy({ $0.mediaID == word.mediaID && $0.speaker == speaker }) {
            let list = names[word.mediaID] ?? []
            if list.indices.contains(speaker) { label = list[speaker].trimmingCharacters(in: .whitespacesAndNewlines) }
            if label.isEmpty { label = "Speaker \(speaker + 1)" }
        }
        return Row(id: "\(word.clipID.uuidString).\(word.index)", clip: word.clipID, start: word.start,
                   timecode: rate.timecode(word.start), detail: label, text: words[run].map(\.text).joined(separator: " "))
    }
}
