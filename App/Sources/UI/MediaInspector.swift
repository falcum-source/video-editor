import EditorCore
import SwiftUI

struct BinDestinationMenu: View {
    @ObservedObject var model: EditorModel
    let id: UUID
    var body: some View {
        Menu("Move to bin", systemImage: "folder") {
            Button("Top level") { model.moveToBin([id], nil) }
            ForEach(model.panel.bins) { bin in
                if bin.id != id && !model.panel.bin(bin.id, isInside: id) {
                    Button(model.binPath(bin.id).map(\.name).joined(separator: " / ")) {
                        model.moveToBin([id], bin.id)
                    }
                }
            }
        }
    }
}

struct MediaInspector: View {
    @ObservedObject var model: EditorModel
    let item: PanelItem
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var notes = ""
    @State private var uses: [MediaPlacement] = []
    @State private var loaded = false
    @State private var removing = false
    @State private var subclipName = ""
    @State private var first: Int64 = 0
    @State private var end: Int64 = 0
    @State private var saved = false
    @State private var targets = SourceEditTargets()
    @State private var failed = false

    private var rate: FrameRate { model.rootProject.settings.frameRate }
    private var span: TimeRange {
        TimeRange(start: rate.time(ofFrame: first), end: rate.time(ofFrame: end))
    }

    var body: some View {
        Group {
            if embedded { form }
            else {
                NavigationStack {
                    form.toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    }
                }
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            name = item.name
            notes = item.notes
            let initial = model.defaultSourceTargets(for: item.mediaID)
            targets = SourceEditTargets(video: initial.video, audio: initial.audio)
            loadRange()
        }
        .task(id: model.rootProject) {
            let project = model.rootProject
            let id = item.id
            let found = await Task.detached { project.whereUsed(id) }.value
            if !Task.isCancelled { uses = found }
        }
    }

    private func loadRange() {
        let project = model.rootProject
        guard let range = item.isSubclip ? project.sourceRange(ofItem: item.id) : project.sourceRange(of: item.id)
        else { return }
        end = rate.frameIndex(at: rate.floor(range.end))
        first = max(0, min(end - 1, rate.frameIndex(at: rate.snap(range.start))))
    }

    private var form: some View {
        Form {
            let entry = model.panel.entry(item.id)
            Section("Details") {
                TextField("Name", text: $name)
                TextField("Notes", text: $notes, axis: .vertical).lineLimit(1...4)
                Button("Save name and notes") {
                    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if model.editProject("Edit media details", { project in
                        try project.renamePanelItem(item.id, to: clean)
                        try project.setNotes(notes, of: item.id)
                    }) { dismiss() }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          (name == item.name && notes == item.notes))
                Picker("Flag", selection: Binding(get: { entry?.flag ?? .none },
                                                  set: { model.setFlag($0, of: [item.id]) })) {
                    ForEach(MediaFlag.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Label", selection: Binding(get: { entry?.label },
                                                   set: { model.setLabel($0, of: [item.id]) })) {
                    Text("No label").tag(nil as MediaLabel?)
                    ForEach(MediaLabel.allCases) { Text($0.title).tag(Optional($0)) }
                }
                Stepper("\(entry?.rating ?? 0) stars", value: Binding(get: { entry?.rating ?? 0 },
                    set: { model.setRating($0, of: [item.id]) }), in: 0...5)
                BinDestinationMenu(model: model, id: item.id)
            }
            if let range = model.rootProject.sourceRange(ofItem: item.mediaID),
               let media = model.rootProject.mediaItem(item.mediaID) {
                let hi = rate.frameIndex(at: rate.floor(range.end))
                if end > first && first >= 0 && end <= hi {
                    let inside = SourceEditTargets.contains(span, item: item.id, in: model.rootProject)
                    source(hi: hi, media: media, inside: inside)
                    placement(media: media, inside: inside)
                }
            }
            if !uses.isEmpty {
                Section("Where used") {
                    ForEach(uses, id: \.clipID) { use in
                        Button {
                            model.player.pause()
                            if model.reveal(use) { dismiss() }
                        } label: {
                            LabeledContent(model.timelineName(of: use) + " · " + use.trackName,
                                           value: rate.timecode(use.range.start))
                        }
                    }
                }
            }
            if item.isSubclip || item.usageCount == 0 {
                Button("Remove from project", role: .destructive) { removing = true }
                    .confirmationDialog("Remove this item? Any subclips of this file are also removed.",
                                        isPresented: $removing, titleVisibility: .visible) {
                        Button("Remove from project", role: .destructive) {
                            if model.removeFromProject([item.id]) { dismiss() }
                        }
                    }
            }
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .disabled(!model.isOpen || model.isDragging)
    }

    private func source(hi: Int64, media: MediaItem, inside: Bool) -> some View {
        Section("Source range") {
            if item.category == .video {
                HStack {
                    SourceFrame(model: model, mediaID: item.mediaID, time: span.start)
                    SourceFrame(model: model, mediaID: item.mediaID, time: rate.time(ofFrame: end - 1))
                }
            }
            Text("Duration  " + rate.timecode(span.duration) + " · Out is exclusive")
                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
            mark("In", value: $first, limits: 0...(end - 1))
            mark("Out", value: $end, limits: (first + 1)...hi)
            if item.isSubclip {
                let unchanged = model.rootProject.sourceRange(ofItem: item.id) == span
                HStack {
                    Button("Update subclip range") { failed = !model.setSubclipRange(item.id, span) }
                        .disabled(unchanged)
                    Spacer()
                    Button("Revert") { loadRange() }.disabled(unchanged)
                }.buttonStyle(.borderless).frame(minHeight: 44)
                Text(inside ? "Clips already on the timeline stay unchanged." :
                        "Update the subclip range before using frames outside it.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if media.kind == .video || media.kind == .audio {
                let marks = model.rootProject.sourceMarks(of: media.id)
                let matches = marks?.inPoint == span.start && marks?.outPoint == span.end
                HStack {
                    Button(matches ? "Source marks saved" : "Save source marks") {
                        failed = !model.editProject("Save source marks") {
                            try SourceEditTargets.save(span, mediaID: media.id, in: &$0)
                        }
                    }.disabled(matches)
                    Spacer()
                    Button("Clear marks") {
                        failed = !model.editProject("Clear source marks") { $0.clearSourceMarks(media.id) }
                        if !failed { loadRange() }
                    }.disabled(marks == nil)
                }.buttonStyle(.borderless).frame(minHeight: 44)
            }
            if failed {
                Text("Couldn’t save this range. Check the source and try again.").font(.caption).foregroundStyle(.orange)
            }
            TextField("New subclip name", text: $subclipName)
            Button(saved ? "Subclip created" : "Create subclip") {
                saved = model.makeSubclip(of: item.id, range: span, name: subclipName, in: item.bin) != nil
            }
            .disabled(saved || !inside)
            .onChange(of: span) { saved = false; failed = false }
            .onChange(of: subclipName) { saved = false }
        }
    }

    private func placement(media: MediaItem, inside: Bool) -> some View {
        let project = model.project
        let warning = targets.warning(in: project, mediaID: media.id)
        let speed = SourceEditTargets.fitSpeed(span, in: project)
        return Section("Timeline targets") {
            if Project.fits(media, on: .video) {
                target("Video", tracks: project.videoTracks, selection: $targets.video)
            }
            if Project.fits(media, on: .audio) {
                target("Audio", tracks: project.audioTracks, selection: $targets.audio)
                if targets.audio != nil && project.settings.audioStreamLayout == .separate && media.audioStreamCount > 1 {
                    Text("The \(media.audioStreamCount) streams start here and continue on unlocked audio tracks. New tracks are added as needed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(speed: speed) }
                VStack { actions(speed: speed) }
            }
            .buttonStyle(.borderless)
            .disabled(!inside || warning != nil)
            if let speed {
                Text(Project.speedRange.contains(speed)
                     ? "Fit to fill · " + speed.formatted(.percent.precision(.fractionLength(0...2))) + " speed"
                     : "Fit to fill requires a speed between 5% and 2,000%.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Set timeline In and Out to fit this range to length.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func actions(speed: Double?) -> some View {
        Button { place(.insert) } label: { actionTitle("Insert") }
        Button { place(.overwrite) } label: { actionTitle("Overwrite") }
        Button { place(.overwrite, fit: true) } label: { actionTitle("Fit to fill") }
            .disabled(!(speed.map { Project.speedRange.contains($0) } ?? false))
    }

    private func actionTitle(_ title: String) -> some View {
        Text(title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
    }

    private func target(_ title: String, tracks: [Track], selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text("Off").tag(nil as UUID?)
            if let id = selection.wrappedValue, !tracks.contains(where: { $0.id == id }) {
                Text("Unavailable").tag(Optional(id)).disabled(true)
            }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                let number = (track.kind == .video ? "V" : "A") + String(index + 1)
                let label = track.name == number ? number : number + " · " + track.name
                Text(label + (track.locked ? " · Locked" : ""))
                    .tag(Optional(track.id)).disabled(track.locked)
            }
        }
    }

    private func mark(_ title: String, value: Binding<Int64>, limits: ClosedRange<Int64>) -> some View {
        VStack {
            Stepper(title + "  " + rate.timecode(rate.time(ofFrame: value.wrappedValue)),
                    value: value, in: limits).monospacedDigit()
            if limits.lowerBound != limits.upperBound {
                Slider(value: Binding(get: { Double(value.wrappedValue) },
                                      set: { value.wrappedValue = Int64($0.rounded()) }),
                       in: Double(limits.lowerBound)...Double(limits.upperBound), step: 1)
                    .accessibilityLabel(title)
            }
        }
    }

    private func place(_ mode: SourceEditMode, fit: Bool = false) {
        let project = model.project
        guard targets.warning(in: project, mediaID: item.mediaID) == nil,
              SourceEditTargets.contains(span, item: item.id, in: model.rootProject) else { return }
        if fit {
            guard let speed = SourceEditTargets.fitSpeed(span, in: project), Project.speedRange.contains(speed) else { return }
        }
        model.player.pause()
        if model.sourceEditItem(item.id, marks: span, mode: mode, videoTrack: targets.video,
                                audioTrack: targets.audio, fitToFill: fit) { dismiss() }
    }
}

struct SourceFrame: View {
    let model: EditorModel
    let mediaID: UUID
    let time: EditorCore.Time
    var asset: ObjectIdentifier?
    var pixels: CGSize?
    var inspecting = false
    var limited = false
    @State private var displayed: (request: SourceStillRequest, image: UIImage)?

    var body: some View {
        let request = SourceStillRequest(media: mediaID, asset: asset, time: time, pixels: pixels,
                                         inspecting: inspecting, limited: limited)
        Color.black.aspectRatio(pixels.map { $0.width / $0.height } ?? 16.0 / 9, contentMode: .fit)
            .overlay {
                if let displayed, request.sameFrame(as: displayed.request) {
                    // The reader rounds both raster dimensions to even pixels.
                    // Scale back to the exact upright aspect of the player.
                    if pixels != nil { Image(uiImage: displayed.image).resizable() }
                    else { Image(uiImage: displayed.image).resizable().scaledToFit() }
                } else if pixels == nil { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .clipped()
            .task(id: request) {
                if let previous = displayed?.request, request.sameFrame(as: previous) {
                    if previous.longSide == request.longSide || (previous.longSide > request.longSide && !limited) { return }
                    if limited { displayed = nil }
                } else { displayed = nil }
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled, let media = model.rootProject.mediaItem(mediaID), matchesAsset else { return }
                let clip = Clip(mediaID: media.id, start: .zero, duration: media.duration)
                let frame = await model.trackingFrame(of: clip, at: time, longSide: request.longSide)
                if !Task.isCancelled, matchesAsset, let frame { displayed = (request, frame) }
            }
    }

    private var matchesAsset: Bool {
        guard let asset else { return true }
        guard let loaded = model.sourceRecording(mediaID) else { return false }
        return ObjectIdentifier(loaded) == asset
    }
}
