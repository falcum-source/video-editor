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
            if let range = (item.isSubclip ? nil : model.rootProject.sourceRange(of: item.id)) ?? item.sourceRange {
                first = rate.frameIndex(at: rate.snap(range.start))
                end = rate.frameIndex(at: rate.snap(range.end))
            }
        }
        .task(id: model.rootProject) {
            let project = model.rootProject
            let id = item.id
            let found = await Task.detached { project.whereUsed(id) }.value
            if !Task.isCancelled { uses = found }
        }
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
            if let range = item.sourceRange {
                let lo = rate.frameIndex(at: rate.snap(range.start))
                let hi = rate.frameIndex(at: rate.snap(range.end))
                if hi > lo && end > first && first >= lo && end <= hi {
                    source(lo: lo, hi: hi)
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

    private func source(lo: Int64, hi: Int64) -> some View {
        Section("Source range") {
            if item.category == .video {
                HStack {
                    SourceFrame(model: model, item: item, time: span.start)
                    SourceFrame(model: model, item: item, time: rate.time(ofFrame: end - 1))
                }
                Text("First and last frames · Out is exclusive").font(.caption).foregroundStyle(.secondary)
            }
            mark("In", value: $first, limits: lo...(end - 1))
            mark("Out", value: $end, limits: (first + 1)...hi)
            TextField("New subclip name", text: $subclipName)
            Button(saved ? "Subclip created" : "Create subclip") {
                saved = model.makeSubclip(of: item.id, range: span, name: subclipName, in: item.bin) != nil
            }
            .disabled(saved)
            .onChange(of: span) { saved = false }
            .onChange(of: subclipName) { saved = false }
            HStack {
                Button("Insert") { place(.insert) }
                Spacer()
                Button("Overwrite") { place(.overwrite) }
                if model.markedRange != nil {
                    Spacer()
                    Button("Fit to fill") { place(.overwrite, fit: true) }
                }
            }.buttonStyle(.borderless).frame(minHeight: 44)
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
        model.player.pause()
        let targets = model.defaultSourceTargets(for: item.mediaID)
        if model.sourceEditItem(item.id, marks: span, mode: mode, videoTrack: targets.video,
                                audioTrack: targets.audio, fitToFill: fit) { dismiss() }
    }
}

private struct SourceFrame: View {
    let model: EditorModel
    let item: PanelItem
    let time: EditorCore.Time
    @State private var image: UIImage?

    var body: some View {
        Color.black.aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .clipShape(.rect(cornerRadius: 6))
            .task(id: time) {
                image = nil
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled, let media = model.rootProject.mediaItem(item.mediaID) else { return }
                let clip = Clip(mediaID: media.id, start: .zero, duration: media.duration)
                let frame = await model.trackingFrame(of: clip, at: time)
                if !Task.isCancelled { image = frame }
            }
    }
}
