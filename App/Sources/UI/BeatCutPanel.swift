import EditorCore
import SwiftUI

struct BeatCutPanel: View {
    @ObservedObject var model: EditorModel
    let source: Clip
    @ObservedObject var progress: AudioAnalysisProgress
    @Environment(\.dismiss) private var dismiss
    @State private var beats: [TimelineBeat] = []
    @State private var trackID: UUID?
    @State private var every = 1
    @State private var perBar = 4
    @State private var preferredBPM = 120.0
    @State private var detecting = false
    @State private var split = true

    private struct Target: Identifiable {
        let id: UUID
        let title: String
        let clips: [UUID]
    }

    private var targets: [Target] {
        let project = model.project
        return (project.videoTracks + project.audioTracks).compactMap { track in
            guard !track.locked, !track.clips.contains(where: { $0.id == source.id }) else { return nil }
            let clips = track.clips.filter {
                $0.range.overlaps(source.range) && (source.linkID == nil || source.linkID != $0.linkID)
            }
            return clips.isEmpty ? nil : Target(id: track.id, title: track.name, clips: clips.map(\.id))
        }
    }

    var body: some View {
        let grid = model.beatGrid(of: source.mediaID)
        VStack(spacing: 0) {
            HStack {
                Label("Beat cuts", systemImage: "scissors").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44).disabled(detecting)
            }
            Divider()
            ScrollView {
                VStack(spacing: 6) {
                    if detecting {
                        ProgressView("Finding beats", value: progress.fraction)
                        Button("Cancel detection") { model.cancelAudioAnalysis() }.frame(minHeight: 44)
                    } else {
                        if let grid {
                            LabeledContent("\(grid.bpm, specifier: "%.1f") BPM") {
                                Text("\(beats.count) beats in clip")
                            }
                            .monospacedDigit()
                            if !beats.isEmpty {
                                beatStrip
                                edits
                            } else {
                                Text("No beats fall inside this clip.").foregroundStyle(Studio.muted)
                            }
                            DisclosureGroup("Detect again") { detection }.frame(minHeight: 44)
                        } else {
                            detection
                        }
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .tint(Studio.sky)
        .interactiveDismissDisabled(detecting)
        .onAppear {
            perBar = grid?.beatsPerBar ?? 4
            loadBeats()
        }
    }

    private func loadBeats() {
        beats = model.project.timelineBeats(clipIDs: [source.id])
    }

    private var detection: some View {
        VStack(spacing: 6) {
            Text("Find the rhythm in this file, then split or trim clips on another track.")
                .foregroundStyle(Studio.muted).frame(maxWidth: .infinity, alignment: .leading)
            Stepper("Beats per bar · \(perBar)", value: $perBar, in: 1...16)
                .frame(minHeight: 44).accessibilityIdentifier("beats.bar")
            LabeledContent("Preferred tempo", value: "\(Int(preferredBPM)) BPM")
            Slider(value: $preferredBPM, in: 60...200, step: 1)
                .frame(minHeight: 44).accessibilityLabel("Preferred tempo")
                .accessibilityValue("\(Int(preferredBPM)) BPM")
            Button {
                let settings = BeatSettings(preferredBPM: preferredBPM, beatsPerBar: perBar)
                detecting = true
                Task { @MainActor in
                    let found = await model.detectBeats(mediaID: source.mediaID, settings: settings)
                    detecting = false
                    if found != nil { loadBeats() }
                    else if model.message != nil { dismiss() }
                }
            } label: {
                Label("Detect beats", systemImage: "waveform").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(progress.isRunning)
        }
    }

    private var beatStrip: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 4) {
                ForEach(beats.indices, id: \.self) { i in
                    let beat = beats[i]
                    let stamp = model.project.settings.frameRate.timecode(beat.time)
                    Button {
                        model.editorSeek(beat.time)
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: beat.isDownbeat ? "diamond.fill" : "diamond")
                            Text(stamp).monospacedDigit().font(.caption2)
                        }
                        .foregroundStyle(beat.isDownbeat ? Studio.gold : Studio.sky)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Studio.card, in: .rect(cornerRadius: 5))
                    }
                    .accessibilityLabel("\(beat.isDownbeat ? "Downbeat" : "Beat") at \(stamp)")
                }
            }
        }
        .frame(height: 50)
    }

    @ViewBuilder private var edits: some View {
        let tracks = targets
        let current = tracks.first(where: { $0.id == trackID }) ?? tracks.first
        HStack {
            Stepper("Every \(every) \(every == 1 ? "beat" : "beats")", value: $every, in: 1...32)
            Button {
                model.addBeatMarkers(clipID: source.id, every: every)
                dismiss()
            } label: {
                Image(systemName: "bookmark.fill").frame(width: 44, height: 44)
            }.accessibilityLabel("Add markers at this interval")
        }
        if let current {
            HStack {
                Text("Edit track")
                Spacer()
                Picker("Edit track", selection: Binding(get: { current.id }, set: { trackID = $0 })) {
                    ForEach(tracks) { track in Text(track.title).tag(track.id) }
                }.labelsHidden().frame(minHeight: 44)
            }
            Picker("Beat edit", selection: $split) {
                Text("Split at beats").tag(true)
                Text("Cut to beats").tag(false)
            }.pickerStyle(.segmented).frame(minHeight: 44)
            Text(split ? "Split overlapping clips in place. Linked clips split too."
                       : "Trim overlapping clips to the beat. Later clips move with the trims.")
                .font(.footnote).foregroundStyle(Studio.muted)
            Button {
                guard !model.isDragging else { return }
                if split {
                    model.splitAtBeats(current.clips, every: every, beatSource: source.id)
                } else {
                    model.cutToBeats(current.clips, every: every, beatSource: source.id)
                }
                dismiss()
            } label: {
                let count = current.clips.count
                Text("\(split ? "Split" : "Trim") \(count) \(count == 1 ? "clip" : "clips")")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Text("Add overlapping clips on another unlocked track to make beat cuts.")
                .foregroundStyle(Studio.muted)
        }
    }
}
