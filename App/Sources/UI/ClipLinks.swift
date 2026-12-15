import EditorCore
import SwiftUI

struct ClipLinkAction: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let compact: Bool
    @State private var choosing = false

    var body: some View {
        let linked = model.selectionIsLinked
        Button {
            model.player.pause()
            if linked { model.unlinkSelection() } else { choosing = true }
        } label: {
            if compact {
                Image(systemName: "link")
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: linked ? "minus.circle.fill" : "plus.circle.fill")
                            .font(.caption2).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .offset(x: 6, y: 6)
                    }
                    .frame(width: 44, height: 44)
            } else {
                Label(linked ? "Unlink clips" : "Link clips", systemImage: "link")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .accessibilityLabel(linked ? "Unlink clips" : "Link clips")
        .accessibilityIdentifier(compact ? "timeline.link" : "inspector.link")
        .sheet(isPresented: $choosing) {
            LinkPicker(model: model, anchor: clip)
        }
    }
}

private struct LinkPicker: View {
    @ObservedObject var model: EditorModel
    let anchor: Clip
    @State private var chosen = Set<UUID>()
    @Environment(\.dismiss) private var dismiss

    // There can be at most one matching clip per track.
    private var candidates: [Clip] {
        model.project.tracks.compactMap { track in
            guard !track.locked, let clip = track.clip(at: anchor.start),
                  clip.id != anchor.id, clip.start == anchor.start, clip.duration == anchor.duration,
                  clip.mediaID != anchor.mediaID || (clip.sourceStart == anchor.sourceStart && clip.speed == anchor.speed)
            else { return nil }
            return clip
        }
    }

    var body: some View {
        let choices = candidates
        NavigationStack {
            List {
                Section {
                    Text("Choose clips to edit together with \(name(anchor)). Their timing stays the same.")
                }
                if choices.isEmpty {
                    Text("Match the start and end of another clip on an unlocked track, then try again.")
                        .foregroundStyle(.secondary)
                } else {
                    Section("Matching clips") {
                        ForEach(choices) { clip in
                            if let location = model.project.locate(clip.id) {
                                row(clip, track: model.project.tracks[location.track])
                            }
                        }
                    }
                }
            }
            .navigationTitle("Link clips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Link") {
                        model.linkSelection([anchor.id] + choices.filter { chosen.contains($0.id) }.map(\.id))
                        dismiss()
                    }
                    .disabled(chosen.isEmpty || model.selection != anchor.id)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func name(_ clip: Clip) -> String {
        clip.title?.text ?? model.project.mediaItem(clip.mediaID)?.name ?? "Clip"
    }

    private func row(_ clip: Clip, track: Track) -> some View {
        let checked = chosen.contains(clip.id)
        return Button {
            let group = Set(model.linkedClips(of: clip.id).map(\.id))
            if checked { chosen.subtract(group) } else { chosen.formUnion(group) }
        } label: {
            HStack {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                Text(track.name).font(.caption.bold())
                Text(name(clip)).lineLimit(1).foregroundStyle(.primary)
                Spacer()
                if clip.linkID != nil { Image(systemName: "link").accessibilityLabel("Linked group") }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("link.choice.\(clip.id)")
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
