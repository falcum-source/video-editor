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
                    .font(.system(size: 17))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: linked ? "minus.circle.fill" : "plus.circle.fill")
                            .font(.system(size: 11)).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .offset(x: 6, y: 6)
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            } else {
                Label(linked ? "Unlink clips" : "Link clips", systemImage: "link")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .accessibilityLabel(linked ? "Unlink clips" : "Link clips")
        .accessibilityIdentifier(compact ? "timeline.link" : "inspector.link")
        .popover(isPresented: $choosing) {
            LinkPicker(model: model, anchor: clip)
        }
    }
}

private struct LinkPicker: View {
    @ObservedObject var model: EditorModel
    let anchor: Clip
    @State private var chosen = Set<UUID>()
    @Environment(\.dismiss) private var dismiss

    private struct Partner: Identifiable {
        let clip: Clip
        let track: Track
        var id: UUID { clip.id }
    }

    // One possible match per track. Keep the track alongside it to avoid searching the
    // timeline again for every visible row.
    private var candidates: [Partner] {
        model.project.tracks.compactMap { track in
            guard !track.locked, let clip = track.clip(at: anchor.start),
                  clip.id != anchor.id, clip.start == anchor.start, clip.duration == anchor.duration,
                  clip.mediaID != anchor.mediaID || (clip.sourceStart == anchor.sourceStart && clip.speed == anchor.speed)
            else { return nil }
            return Partner(clip: clip, track: track)
        }
    }

    var body: some View {
        let choices = candidates
        let ids = choices.map(\.id).filter { chosen.contains($0) }
        let enabled = !ids.isEmpty && ids.count == chosen.count && model.selection == anchor.id
        ClipToolPanel(title: "Link clips", action: "Link", enabled: enabled,
                      height: min(418, 150 + 50 * CGFloat(max(1, choices.count))), anchored: true, apply: {
            model.linkSelection([anchor.id] + ids)
            dismiss()
        }) {
            Text(name(anchor)).font(.subheadline.bold()).lineLimit(2)
            if choices.isEmpty {
                Text("Match the start and end of another clip on an unlocked track, then try again.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Choose clips to edit together. Timing stays the same.")
                    .foregroundStyle(.secondary)
                if chosen.count != ids.count {
                    Text("Check the timing and locks on all linked tracks.").foregroundStyle(.orange)
                }
                ForEach(choices) { partner in
                    row(partner.clip, track: partner.track)
                }
            }
        }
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
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(.tint)
                Text(track.name).font(.caption.bold()).lineLimit(1)
                    .foregroundStyle(track.kind == .audio ? Color.mint : Color.accentColor)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.white.opacity(0.06), in: .rect(cornerRadius: 4))
                Text(name(clip)).lineLimit(1).foregroundStyle(.primary)
                Spacer()
                if clip.linkID != nil { Image(systemName: "link").accessibilityLabel("Linked group") }
            }
        }
        .buttonStyle(ClipToolChoice(selected: checked))
        .accessibilityLabel("\(track.name), \(name(clip))" + (clip.linkID == nil ? "" : ", linked group"))
        .accessibilityIdentifier("link.choice.\(clip.id)")
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
