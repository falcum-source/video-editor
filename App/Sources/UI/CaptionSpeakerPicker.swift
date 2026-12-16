import EditorCore
import SwiftUI

struct CaptionSpeakerPicker: View {
    @ObservedObject var model: EditorModel
    let trackID: UUID
    @State private var list: DialogueSpeakers?
    @State private var expanded = false
    @State private var editing: DialogueSpeakerDraft?
    @State private var failed = false
    @State private var staleNames = false
    @State private var revision = 0

    private struct Request: Equatable {
        let scope: DialogueSpeakers.Scope
        let revision: Int
    }

    var body: some View {
        if let track = model.project.track(trackID), track.kind == .video {
            let scope = DialogueSpeakers.Scope(projectID: model.project.id,
                                                sequence: model.project.focusedSequence, track: track)
            VStack(spacing: 0) {
                if let list, list.scope == scope {
                    controls(list)
                } else if failed {
                    Button("Retry loading speaker names") { revision += 1 }
                        .frame(minHeight: 46)
                }
            }
            .task(id: Request(scope: scope, revision: revision)) {
                do {
                    let loaded = try await model.dialogueSpeakers(scope)
                    guard !Task.isCancelled else { return }
                    list = loaded
                    failed = false
                } catch {
                    if !Task.isCancelled { failed = true; list = nil }
                }
            }
            .alert("Speaker names changed", isPresented: $staleNames) {
                Button("OK") {}
            } message: {
                Text("Check the updated names before assigning this caption.")
            }
            .sheet(item: $editing, onDismiss: { revision += 1 }) { draft in
                DialogueSpeakerEditor(draft: draft) { name, color in
                    model.changeDialogueSpeaker(draft.voice.id, name: name, color: color, in: draft.list)
                }
            }
        }
    }

    @ViewBuilder
    private func controls(_ list: DialogueSpeakers) -> some View {
        let track = list.scope.track
        let names = model.captionSpeakerNames(on: trackID).merging(list.aliases.values) { _, chosen in chosen }
        if let clip = model.selectedClip, clip.title?.words.isEmpty == false,
           clip.graphic == nil, track.clips.contains(where: { $0.id == clip.id }) {
            assignment(clip, list: list, names: names)
                .disabled(track.locked || model.isDragging)
        }
        if !list.voices.isEmpty {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.2")
                    Text("Speakers on this track").fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text("\(list.voices.count)").monospacedDigit()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Speakers on this track")
            .accessibilityValue("\(list.voices.count), \(expanded ? "expanded" : "collapsed")")
            .accessibilityHint("Show or hide speaker names and colours.")
            .accessibilityIdentifier("caption.speakers")
            if expanded {
                if track.locked {
                    Text("Unlock this track to edit its speakers.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(list.voices.keys.sorted(), id: \.self) { id in
                    if let voice = list.voices[id] {
                        let label = name(id, names: names)
                        HStack(spacing: 0) {
                            row(voice, in: list, name: label)
                            if voice.hasDialogue && track.isCaptions && !track.hidden {
                                DialogueSubjectButton(model: model, trackID: trackID, speaker: id, name: label)
                            }
                        }
                        .disabled(track.locked || model.isDragging)
                    }
                }
            }
        }
        if list.hasUnassigned, expanded || list.voices.isEmpty {
            Text("Select a caption and choose its speaker to label unassigned words.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
    }

    private func row(_ voice: DialogueSpeakers.Voice, in list: DialogueSpeakers, name: String) -> some View {
        let color = voice.color.map(DialogueSpeakerEditor.colorName) ?? (voice.mixedColors ? "Mixed colours" : "Shared lines")
        let number = "Speaker \(voice.id + 1)"
        return Button {
            editing = DialogueSpeakerDraft(voice: voice, list: list, fallback: self.name(voice.id, names: model.captionSpeakerNames(on: trackID)))
        } label: {
            HStack(spacing: 10) {
                if let color = voice.color {
                    Circle().fill(color.captionColor).frame(width: 14, height: 14)
                        .overlay { Circle().stroke(Color.white.opacity(0.35)) }
                } else {
                    Image(systemName: "circle.dotted").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(name == number ? color : "\(number) · \(color)").font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "pencil").foregroundStyle(Color.accentColor)
            }
            .padding(.vertical, 5).padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background(Color.black.opacity(0.16))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(name == number ? name : "\(number), \(name)")
        .accessibilityValue(color)
        .accessibilityHint("Edit this speaker’s name and colour on this track.")
        .accessibilityIdentifier("caption.speakers.edit.\(voice.id)")
    }

    private func assignment(_ clip: Clip, list: DialogueSpeakers, names: [Int: String]) -> some View {
        let words = clip.title?.words ?? []
        let assigned = Set(words.map(\.speaker))
        let current = assigned.count == 1 ? words.first?.speaker : nil
        let indices = Set(0..<6).union(names.keys).union(list.voices.keys).filter { (0..<64).contains($0) }.sorted()
        let label = current.map { DialogueSpeakerNames.choice($0, names: names) } ?? (assigned.count > 1 ? "Mixed" : "Unassigned")
        return Menu {
            Section("Recording names need matching words. Track names stay.") {
                ForEach(indices, id: \.self) { speaker in
                    Button {
                        assignChoice(speaker, to: clip, in: list, shown: names)
                    } label: {
                        Label(DialogueSpeakerNames.choice(speaker, names: names),
                              systemImage: current == speaker ? "checkmark" : "person")
                    }
                    .accessibilityIdentifier("caption.speaker.\(speaker)")
                }
            }
            Divider()
            Button("Clear speaker") { assign(nil, to: clip, in: list) }
                .disabled(assigned.compactMap { $0 }.isEmpty)
        } label: {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Caption speaker")
                        Spacer(minLength: 0)
                        currentLabel(label, speaker: current, clip: clip)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Caption speaker")
                        currentLabel(label, speaker: current, clip: clip)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Color.white.opacity(0.055))
            .contentShape(Rectangle())
        }
        .tint(Color(red: 0.49, green: 0.75, blue: 1))
        .accessibilityLabel("Caption speaker")
        .accessibilityValue(label)
        .accessibilityHint("Changes the speaker and colour of this caption only.")
        .accessibilityIdentifier("caption.speaker")
    }

    private func currentLabel(_ label: String, speaker: Int?, clip: Clip) -> some View {
        HStack(spacing: 6) {
            if let speaker, (0..<64).contains(speaker), let title = clip.title {
                Circle().fill(DialogueSpeakers.color(title).captionColor).frame(width: 10, height: 10)
            }
            Text(label)
        }
    }

    private func name(_ speaker: Int, names: [Int: String]) -> String {
        guard (0..<64).contains(speaker) else { return "Unknown" }
        return names[speaker] ?? "Speaker \(speaker + 1)"
    }

    private func assignChoice(_ id: Int, to clip: Clip, in list: DialogueSpeakers, shown: [Int: String]) {
        let names = model.captionSpeakerNames(on: trackID).merging(list.aliases.values) { _, chosen in chosen }
        guard list.aliases.current, names == shown else {
            self.list = nil
            revision += 1
            staleNames = true
            return
        }
        assign(id, to: clip, in: list)
    }

    private func assign(_ id: Int?, to clip: Clip, in list: DialogueSpeakers) {
        let scope = list.scope
        guard !model.isGone, !model.isDragging, !scope.track.locked, model.selection == clip.id,
              model.project.id == scope.projectID, model.project.focusedSequence == scope.sequence,
              model.project.track(scope.track.id) == scope.track,
              let style = list.assignment(id, for: clip) else { return }
        model.player.pause()
        _ = model.setCaptionSpeaker(clip.id, speaker: id, style: style)
    }
}
