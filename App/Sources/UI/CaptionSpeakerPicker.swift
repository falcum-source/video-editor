import EditorCore
import SwiftUI

// NEEDS ENGINE: replace this UI placeholder with on-device speaker detection on EditorModel.
// The recogniser currently returns timing only. Never infer speakers from gaps in speech.
extension EditorModel {
    var supportsSpeakerDetection: Bool { false }

    @MainActor
    func detectTimelineSpeakers(locale: Locale) async -> Bool { false }
}

struct CaptionSpeakerPicker: View {
    @ObservedObject var model: EditorModel
    let clip: Clip

    // Shorter transcripts can contain placeholder names inserted before a named speaker.
    private var speakerNames: [Int: String] {
        var names = model.captionSpeakerNames
        for transcript in model.transcripts.all.values {
            for (id, name) in transcript.speakers.prefix(64).enumerated()
            where names[id] == "Speaker \(id + 1)" && !name.isEmpty {
                names[id] = name
            }
        }
        return names
    }

    private var locked: Bool {
        guard let location = model.project.locate(clip.id) else { return true }
        return model.project.tracks[location.track].locked
    }

    var body: some View {
        let names = speakerNames
        let words = clip.title?.words ?? []
        let assigned = Set(words.map(\.speaker))
        let current = assigned.count == 1 ? words.first?.speaker : nil
        let label = current.map { name($0, names: names) } ?? (assigned.count > 1 ? "Mixed" : "Unassigned")
        let indices = Set(0..<6).union(names.keys).union(words.compactMap(\.speaker))
            .filter { (0..<64).contains($0) }.sorted()
        Menu {
            ForEach(indices, id: \.self) { speaker in
                Button {
                    assign(speaker)
                } label: {
                    Label(name(speaker, names: names), systemImage: current == speaker ? "checkmark" : "person")
                }
                .accessibilityIdentifier("caption.speaker.\(speaker)")
            }
            Divider()
            Button("Clear speaker") { assign(nil) }
                .disabled(assigned.compactMap { $0 }.isEmpty)
        } label: {
            HStack(spacing: 8) {
                Text("Caption speaker")
                Spacer(minLength: 0)
                if let current, indices.contains(current) {
                    let colors = CaptionSpeakerStyle.palette
                    Circle().fill(colors[current % colors.count].captionColor)
                        .frame(width: 9, height: 9)
                }
                Text(label).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .tint(Color(red: 0.49, green: 0.75, blue: 1))
        .disabled(locked || model.isDragging)
        .accessibilityLabel("Caption speaker")
        .accessibilityValue(label)
        .accessibilityHint("Changes the speaker and colour of this caption only.")
        .accessibilityIdentifier("caption.speaker")
    }

    private func name(_ speaker: Int, names: [Int: String]) -> String {
        guard (0..<64).contains(speaker) else { return "Unknown" }
        return names[speaker] ?? "Speaker \(speaker + 1)"
    }

    private func assign(_ speaker: Int?) {
        guard model.selection == clip.id, !locked, let live = model.project.clip(clip.id),
              var title = live.title, !title.words.isEmpty else { return }
        model.player.pause()
        // Keep the current font, animation and position. Clear only a colour supplied by the speaker palette.
        let colors = CaptionSpeakerStyle.palette
        if speaker == nil, let previous = title.words.compactMap(\.speaker).first, previous >= 0,
           title.color == colors[previous % colors.count] {
            title.color = .white
        }
        let style = CaptionStyle(title: title, verticalPosition: live.transform.y)
            .withSpeakerColors(count: (speaker ?? -1) + 1)
        _ = model.setCaptionSpeaker(live.id, speaker: speaker, style: style)
    }
}
