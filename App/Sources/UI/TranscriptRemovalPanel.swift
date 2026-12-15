import EditorCore
import SwiftUI

struct TranscriptRemovalPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var store: TranscriptStore
    let preview: TranscriptRemoval
    @Environment(\.dismiss) private var dismiss
    @State private var matches: [TranscriptRemoval.Match] = []
    @State private var selected: Set<Int> = []
    @State private var ripple = true
    @State private var loaded = false
    @State private var error: String?
    @State private var playing: TranscriptRemoval.Match?
    @State private var confirm = false

    private var current: Bool {
        preview.isCurrent(project: model.project, path: model.timelinePath, files: store.all)
    }

    var body: some View {
        let cuts = preview.cuts(matches, selected: selected)
        let duration = cuts.reduce(Time.zero) { $0 + $1.duration }
        let title = ripple ? "Delete selected" : "Lift selected"
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Cancel") { dismiss() }.frame(minHeight: 44)
                Spacer()
                Text(preview.query ?? "Selected words").lineLimit(1).font(.headline)
                Spacer()
                Button(selected.count == matches.count ? "Clear" : "Select all") {
                    selected = selected.count == matches.count ? [] : Set(matches.map(\.id))
                    error = nil
                }.frame(minHeight: 44).disabled(matches.isEmpty)
            }
            Picker("After removal", selection: $ripple) {
                Text("Close gaps").tag(true)
                Text("Leave gaps").tag(false)
            }.pickerStyle(.segmented).frame(minHeight: 44)
            Text("Cuts include whole words and pauses between them on every unlocked track. Locked tracks stay in place.")
                .font(.caption).foregroundStyle(.secondary)
            if !current {
                Text("The timeline or transcript changed. Search again.").foregroundStyle(.orange)
            } else if let error {
                Text(error).foregroundStyle(.orange)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !loaded {
                        ProgressView("Preparing matches…")
                    } else if matches.isEmpty {
                        Text("No words with usable timing.")
                    }
                    ForEach(matches) { hit in
                        Divider()
                        row(hit)
                    }
                }
            }
            HStack {
                Text("\(selected.count) of \(matches.count) · \(duration.seconds, specifier: "%.2f") s")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button(title, role: .destructive) {
                    stop()
                    confirm = true
                }
                .frame(minHeight: 44).disabled(!current || cuts.isEmpty)
                .confirmationDialog("Remove \(cuts.count) time ranges?", isPresented: $confirm, titleVisibility: .visible) {
                    Button(title, role: .destructive) { apply() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(ripple ? "Video, sound and captions on unlocked tracks will move earlier. Undo restores all cuts."
                                : "Video, sound and captions on unlocked tracks will have gaps. Undo restores all cuts.")
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
        .tint(Studio.sky)
        .task {
            let input = preview
            let result = await Task.detached { input.matches() }.value
            guard !Task.isCancelled else { return }
            matches = result
            ripple = preview.ripple
            if preview.query == nil, let first = result.first { selected = [first.id] }
            loaded = true
        }
        .onReceive(model.player.clock.$time) { time in
            if let playing, time >= playing.span.end { stop() }
        }
        .onChange(of: current) { _, value in if !value { stop() } }
        .onDisappear { stop() }
    }

    private func row(_ hit: TranscriptRemoval.Match) -> some View {
        let time = preview.project.settings.frameRate.timecode(hit.span.start)
        let active = playing?.id == hit.id
        return HStack(spacing: 4) {
            Button {
                stop()
                if !active {
                    model.player.seek(to: hit.span.start)
                    playing = hit
                    model.player.play()
                }
            } label: {
                Image(systemName: active ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
            }.accessibilityLabel(active ? "Pause match" : "Play match at \(time)")
            Button {
                if !selected.insert(hit.id).inserted { selected.remove(hit.id) }
                error = nil
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(time) · \(hit.span.duration.seconds, specifier: "%.2f") s")
                            .font(.caption.monospacedDigit()).foregroundStyle(Studio.sky)
                        Text(hit.text).fontWeight(.semibold)
                        if hit.context != hit.text {
                            Text(hit.context).font(.caption).foregroundStyle(.secondary)
                        }
                        if hit.crossesClips {
                            Text("Spans multiple clips").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Image(systemName: selected.contains(hit.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(Studio.sky).frame(width: 44, height: 44)
                }.frame(minHeight: 52).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select \(hit.text) at \(time)")
            .accessibilityIdentifier("transcript.match.\(hit.id)")
            .accessibilityAddTraits(selected.contains(hit.id) ? .isSelected : [])
        }.disabled(!current)
    }

    private func stop() {
        playing = nil
        model.player.pause()
    }

    private func apply() {
        guard current else { return }
        stop()
        if model.removeReviewedWords(preview, selected: selected, ripple: ripple) { dismiss() }
        else {
            error = model.message ?? "Couldn’t remove those words."
            model.message = nil
        }
    }
}
