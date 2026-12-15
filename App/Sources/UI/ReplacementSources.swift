import EditorCore
import SwiftUI

struct ReplacementSources: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let original: MediaItem
    let close: () -> Void
    @State private var query = ""

    var body: some View {
        let offline = Set(model.unlinkedMedia.map(\.id))
        let items = model.project.media.filter {
            $0.id != original.id && $0.kind != .title && $0.kind != .adjustment &&
            (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
        }
        List {
            Section("Replace “\(original.name)” with") {
                if items.isEmpty {
                    Text("No other media found. Import a replacement or change the search.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    let missing = offline.contains(item.id)
                    let usable = !missing && model.canReplaceClip(clip.id, with: item.id)
                    NavigationLink {
                        ReplacementSettings(model: model, clip: clip, original: original,
                                            item: item, close: close)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: icon(item)).foregroundStyle(Studio.sky).frame(width: 22)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).lineLimit(1).truncationMode(.middle)
                                if !usable {
                                    Text(missing ? "Offline" : "Incompatible with this clip")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if !item.hasNoLength {
                                    Text(model.project.settings.frameRate.timecode(item.duration))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(!usable)
                    .accessibilityLabel("Use " + item.name)
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Search project media")
        .navigationTitle("Replace with clip")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func icon(_ item: MediaItem) -> String {
        switch item.kind {
        case .audio: return "waveform"
        case .sequence: return "square.stack.3d.up"
        case .image: return "photo"
        default: return "film"
        }
    }
}

private struct ReplacementSettings: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let original: MediaItem
    let item: MediaItem
    let close: () -> Void
    @State private var alignment = AlignmentChoice.source
    @State private var linked = true
    @State private var confirmAll = false
    @State private var frameIndex: Int64 = 0

    private enum AlignmentChoice: Hashable { case source, same, match }

    private var rate: FrameRate { model.project.settings.frameRate }
    private var last: Int64 { max(0, rate.frameIndex(at: item.duration - Time(flicks: 1))) }
    private var source: Time { rate.time(ofFrame: frameIndex) }
    private var valid: Bool {
        model.isOpen && !model.isDragging && !model.isRecordingVoiceOver && !model.isImporting &&
        !model.exporter.isExporting && model.selection == clip.id && model.project.clip(clip.id) == clip &&
        model.project.mediaItem(item.id) == item && model.canReplaceClip(clip.id, with: item.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(item.name).font(.headline)
                if !item.hasNoLength {
                    Picker("Start", selection: $alignment) {
                        Text("Source In").tag(AlignmentChoice.source)
                        Text("Same time").tag(AlignmentChoice.same)
                        Text("Match frame").tag(AlignmentChoice.match)
                    }
                    .pickerStyle(.segmented)
                    .frame(minHeight: 44)
                    switch alignment {
                    case .source:
                        let mark = model.sourceMarks(of: item.id)?.inPoint ?? .zero
                        Text("Start at the source In mark (\(rate.timecode(mark))).")
                    case .same:
                        Text("Keep the original media time where possible.")
                    case .match:
                        framePicker
                    }
                } else {
                    Text("The still replaces the picture at normal speed for the full clip length.")
                }
                if clip.linkID != nil {
                    Toggle("Replace linked clips", isOn: $linked).frame(minHeight: 44)
                    Text(linked ? "Missing audio streams remove their linked sound clips."
                         : "The selected clip leaves its link group. Other clips keep their media.")
                        .foregroundStyle(.secondary)
                }
                Text("Keeps duration and effects. Stabilisation resets.")
                    .foregroundStyle(.secondary)
                Button {
                    apply()
                } label: {
                    Text("Replace selected clip").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("replace.selected")
                Divider()
                Button("Replace everywhere…", role: .destructive) { confirmAll = true }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("replace.all")
            }
            .font(.subheadline)
            .padding(14)
            .disabled(!valid)
        }
        .navigationTitle("Replace “\(original.name)”")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .alert("Replace everywhere?", isPresented: $confirmAll) {
            Button("Replace everywhere", role: .destructive) {
                guard valid else { return }
                let report = model.replaceMediaEverywhere(original.id, with: item.id)
                if let report, !report.replaced.isEmpty, report.skipped.isEmpty {
                    model.message = "Replaced \(report.replaced.count) clip\(report.replaced.count == 1 ? "" : "s")."
                }
                close()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replace “\(original.name)” with “\(item.name)” in the main timeline and nested sequences? This uses the same media time and replaces linked sound regardless of the settings above. Missing sound tracks are removed. Locked or incompatible clips are skipped. Undo restores the whole change.")
        }
    }

    private var framePicker: some View {
        let target = model.snappedPlayhead.clamped(clip.start, clip.end)
        let start = source - (clip.sourceTime(at: target) - clip.sourceStart)
        let needed = clip.freeze ? rate.frame : clip.sourceDuration
        return VStack(alignment: .leading, spacing: 6) {
            if item.kind == .video {
                ReplacementThumbnail(model: model, item: item, source: source)
            }
            Stepper(value: $frameIndex, in: 0...last) {
                Text("Source \(rate.timecode(source))").monospacedDigit()
            }
            .frame(minHeight: 44)
            .accessibilityLabel("Source frame")
            .accessibilityValue(rate.timecode(source))
            if last > 0 {
                Slider(value: Binding(get: { Double(frameIndex) },
                                      set: { frameIndex = Int64($0.rounded()) }),
                       in: 0...Double(last), step: 1)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Scrub source")
                    .accessibilityValue(rate.timecode(source))
            }
            Text("Timeline \(rate.timecode(target))").monospacedDigit()
            if start < .zero || start + needed > item.duration {
                Text("The exact match falls outside the source. The start will shift to fit if possible.")
                    .foregroundStyle(Studio.gold)
            }
        }
        .onAppear {
            let mark = model.sourceMarks(of: item.id)?.inPoint ?? .zero
            frameIndex = min(last, max(0, rate.frameIndex(at: mark)))
        }
    }

    private func apply() {
        guard valid else { return }
        if alignment == .match {
            model.replaceClipMatchingFrame(clip.id, with: item.id, sourceTime: source, linkedSound: linked)
        } else {
            model.replaceClip(clip.id, with: item.id, alignment: alignment == .same ? .sameSourceTime : .sourceIn,
                              linkedSound: linked)
        }
        close()
    }
}

private struct ReplacementThumbnail: View {
    let model: EditorModel
    let item: MediaItem
    let source: Time
    @State private var image: UIImage?
    @State private var loading = true

    var body: some View {
        Color.black
            .frame(height: 100)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if loading {
                    ProgressView()
                } else {
                    Text("Frame unavailable").font(.caption)
                }
            }
            .task(id: source) {
                loading = true
                image = nil
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                let media = Clip(mediaID: item.id, start: .zero, duration: item.duration)
                let frame = await model.trackingFrame(of: media, at: source)
                guard !Task.isCancelled else { return }
                image = frame
                loading = false
            }
    }
}
