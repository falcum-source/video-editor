import Combine
import EditorCore
import SwiftUI

struct MulticamSetup: View {
    private enum Sync: String, CaseIterable {
        case start = "Start", audio = "Sound", cue = "Sync point", timecode = "Timecode"
    }

    @ObservedObject var model: EditorModel
    @ObservedObject var progress: AudioAnalysisProgress
    @Environment(\.dismiss) private var dismiss
    private enum Field: Hashable { case name, seconds(UUID) }
    @FocusState private var editing: Field?
    @State private var sync = Sync.start
    @State private var name = ""
    @State private var ids: [UUID] = []
    @State private var offsets: [UUID: String] = [:]
    @State private var insert = false
    @State private var working = false

    private var sources: [MediaItem] {
        let project = model.project
        return project.media.filter { ($0.kind == .video || $0.kind == .audio) && $0.duration >= project.settings.frameRate.frame }
    }

    private func offset(_ item: MediaItem) -> Time? {
        guard let value = try? Double(offsets[item.id] ?? "0", format: .number),
              value >= 0, value <= 86400, sync != .cue || value < item.duration.seconds else { return nil }
        return Time(seconds: value)
    }

    var body: some View {
        let chosen = ids.compactMap { model.project.mediaItem($0) }
        let times = chosen.compactMap(offset)
        let valid = chosen.count == ids.count && chosen.count >= 2 && chosen.first?.kind == .video
            && (sync != .audio || chosen.allSatisfy { $0.hasAudio || $0.kind == .audio })
            && (sync == .start || sync == .audio || times.count == chosen.count)
        VStack(spacing: 0) {
            HStack {
                Text("Create multicam").font(.headline)
                Spacer(minLength: 0)
                if editing != nil {
                    Button { editing = nil } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("multicam.hideKeyboard")
                }
                Button("Cancel") {
                    if working { model.cancelAudioAnalysis() } else { dismiss() }
                }.frame(minHeight: 44)
            }.padding(.horizontal)
            if working {
                ProgressView("Synchronising by sound", value: progress.fraction).padding()
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Sequence name (optional)", text: $name)
                            .focused($editing, equals: .name)
                            .submitLabel(.done)
                            .onSubmit { editing = nil }
                            .textFieldStyle(.roundedBorder).frame(minHeight: 44)
                        HStack {
                            Text("Synchronise by")
                            Spacer()
                            Picker("Synchronise by", selection: $sync) {
                                ForEach(Sync.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }.labelsHidden().frame(minHeight: 44)
                        }
                        Text(hint).font(.footnote).foregroundStyle(Studio.muted)
                        ForEach(sources) { source in
                            sourceRow(source)
                        }
                        Toggle("Place at playhead", isOn: $insert).frame(minHeight: 44)
                    }
                    .padding(.horizontal)
                }
                .scrollDismissesKeyboard(.interactively)
                Button {
                    editing = nil
                    create(times)
                } label: {
                    Text("Create sequence").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("multicam.create")
                .disabled(!valid || model.isDragging || (sync == .audio && progress.isRunning))
                .padding(.horizontal)
            }
        }
        .padding(.vertical, 10)
        .font(.subheadline)
        .background(Studio.panel)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(working)
    }

    private var hint: String {
        switch sync {
        case .start: return "Pick a camera first, then more cameras or a recorder. Files start together."
        case .audio: return "Each recording needs sound. The first camera is the reference."
        case .cue: return "Enter the same event’s position in seconds inside each file."
        case .timecode: return "Enter each file’s start timecode in seconds from midnight."
        }
    }

    private func sourceRow(_ item: MediaItem) -> some View {
        let index = ids.firstIndex(of: item.id)
        return HStack {
            Button {
                if let index { ids.remove(at: index) }
                else { ids.append(item.id) }
                if let first = ids.first, model.project.mediaItem(first)?.kind == .audio,
                   let camera = ids.firstIndex(where: { model.project.mediaItem($0)?.kind == .video }) {
                    let firstCamera = ids.remove(at: camera)
                    ids.insert(firstCamera, at: 0)
                }
            } label: {
                HStack {
                    Image(systemName: item.kind == .video ? "video" : "waveform").frame(width: 20)
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let index { Text("\(index + 1)").bold() }
                }.padding(.horizontal, 10).frame(minHeight: 44)
                    .background(index == nil ? Studio.card : Studio.sky.opacity(0.2), in: .rect(cornerRadius: 6))
            }
            .accessibilityLabel(item.name)
            .accessibilityValue(index.map { "Angle \($0 + 1)" } ?? "Not selected")
            .disabled(index == nil && ids.isEmpty && item.kind == .audio)
            if index != nil && (sync == .cue || sync == .timecode) {
                TextField("Seconds", text: Binding(get: { offsets[item.id] ?? "0" }, set: { offsets[item.id] = $0 }))
                    .focused($editing, equals: .seconds(item.id))
                    .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                    .onSubmit { editing = nil }
                    .foregroundStyle(offset(item) == nil ? Color.red : Color.primary)
                    .frame(width: 86, height: 44)
                    .accessibilityLabel("\(item.name) seconds")
            }
        }
    }

    private func create(_ times: [Time]) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? nil : trimmed
        working = true
        Task { @MainActor in
            let id: UUID?
            switch sync {
            case .start: id = model.createMulticam(ids, name: title)
            case .cue: id = model.createMulticam(ids, sync: .syncPoints(times), name: title)
            case .timecode: id = model.createMulticam(ids, sync: .timecode(times), name: title)
            case .audio: id = await model.createMulticamSyncedBySound(ids, name: title)
            }
            if let id, insert { model.placeMulticamAtPlayhead(id) }
            working = false
            if id != nil || model.message != nil { dismiss() }
        }
    }
}

struct MulticamSwitch: View {
    @ObservedObject var model: EditorModel
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "rectangle.split.2x2").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Switch cameras")
        .popover(isPresented: $open) {
            AngleSwitcher(model: model)
                .frame(idealWidth: 306, idealHeight: 228)
                .presentationCompactAdaptation(.popover)
                .preferredColorScheme(.dark)
        }
    }
}

private struct AngleSwitcher: View {
    @ObservedObject var model: EditorModel
    @State private var current: UUID?
    @State private var playing = false
    @State private var failed = false

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Multicam").font(.headline)
                Spacer()
                Button { model.player.togglePlay() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(playing ? "Pause multicam" : "Play multicam")
            }
            if let clip = model.multicamClipAtPlayhead,
               let info = model.project.nestedSequence(clip.mediaID)?.multicam {
                controls(clip, info)
            } else {
                Text("Place the playhead over a multicam clip to switch cameras.")
                    .foregroundStyle(Studio.muted)
            }
            if failed { Text("Couldn’t switch here. Check track locks.").foregroundStyle(Studio.gold) }
        }
        .font(.subheadline)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .onReceive(model.player.$isPlaying.removeDuplicates()) { playing = $0 }
        // Observe clip boundaries only while this panel is open. Edits use the exact playhead at the tap.
        .onReceive(model.player.clock.$time.throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .map { _ in model.multicamClipAtPlayhead?.id }.removeDuplicates()) { current = $0 }
        .onChange(of: current) { failed = false }
    }

    @ViewBuilder
    private func controls(_ clip: Clip, _ info: MulticamInfo) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                ForEach(info.angles.indices, id: \.self) { index in
                    if info.angles[index].videoTrackID != nil {
                        let selected = index == (clip.multicamAngle ?? 0)
                        Button {
                            guard model.multicamClipAtPlayhead?.mediaID == clip.mediaID else { failed = true; return }
                            failed = !model.switchAngle(index)
                        } label: {
                            Label(info.angles[index].name, systemImage: selected ? "video.fill" : "video")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(StudioButton(emphasized: selected))
                        .accessibilityValue(selected ? "On air" : "Available")
                        .accessibilityIdentifier("multicam.angle.\(index)")
                    }
                }
            }
        }
        .frame(minHeight: 54)
        .scrollBounceBehavior(.basedOnSize)
        if info.angles.contains(where: { $0.audioTrackID != nil }) {
            HStack {
                Text("Sequence audio")
                Spacer()
                Picker("Sequence audio", selection: Binding(
                    get: { info.audioFollowsVideo ? -1 : info.audioAngle },
                    set: { index in
                        failed = !model.setMulticamAudio(of: clip.id, angle: index < 0 ? info.audioAngle : index,
                                                         followsVideo: index < 0)
                    }
                )) {
                    Text("Follow video").tag(-1)
                    ForEach(info.angles.indices, id: \.self) { index in
                        if info.angles[index].audioTrackID != nil { Text(info.angles[index].name).tag(index) }
                    }
                }.labelsHidden().frame(minHeight: 44).accessibilityIdentifier("multicam.audio")
            }
        }
    }
}
