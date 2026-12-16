import EditorCore
import SwiftUI

struct StillExportScreen: View {
    @ObservedObject var model: EditorModel
    @State private var range: ExportRange
    @State private var sequence = false
    @State private var single = StillExportSettings()
    @State private var batch: StillExportSettings
    @State private var interval: String
    @State private var sheet = false
    @State private var columns = 4
    @State private var saving = false
    @State private var work: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var cancelling = false
    @State private var images: [URL] = []
    @State private var recordingReviews: [RecordingReview] = []
    @State private var contact: URL?
    @State private var error: String?

    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    init(model: EditorModel, range: ExportRange) {
        self.model = model
        _range = State(initialValue: range)
        let duration = range.resolve(in: model.project)?.duration.seconds ?? 0
        _interval = State(initialValue: String(max(3, Int(ceil(duration / 24)))))
        let portrait = model.project.settings.height > model.project.settings.width
        let size = ExportResolution.custom(width: portrait ? 0 : 640, height: portrait ? 640 : 0)
        _batch = State(initialValue: StillExportSettings(format: .jpeg, resolution: size))
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.stillFormats.isEmpty {
                ContentUnavailableView("Image export unavailable", systemImage: "photo")
            } else if !images.isEmpty {
                StillResults(model: model, images: images, contact: contact, missingSheet: sequence && sheet && contact == nil,
                             saving: $saving) {
                    images = []
                    contact = nil
                }
            } else if work != nil {
                VStack(spacing: 16) {
                    if sequence {
                        ProgressView(value: progress) {
                            Text(cancelling ? "Cancelling…" : "Exporting frames…")
                        } currentValueLabel: {
                            Text(progress.formatted(.percent)).monospacedDigit()
                        }
                    } else {
                        ProgressView(cancelling ? "Cancelling…" : "Exporting frame…")
                    }
                    Button("Cancel export") {
                        cancelling = true
                        work?.cancel()
                    }
                    .frame(minHeight: 44)
                    .disabled(cancelling)
                }
                .padding()
            } else {
                options
            }
        }
        .navigationTitle("Still images")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(work != nil || saving)
        .interactiveDismissDisabled(work != nil || saving)
        .onDisappear { work?.cancel() }
        .tint(sky)
    }

    private var seconds: Double? {
        guard let value = Double(interval.replacingOccurrences(of: ",", with: ".")),
              (0.1...86400).contains(value) else { return nil }
        return value
    }

    private var options: some View {
        let project = model.project
        let rate = project.settings.frameRate
        let still = sequence ? $batch : $single
        let frames = FrameSequenceSettings(still: batch, interval: seconds ?? 10, range: range,
                                           contactSheetColumns: sheet ? columns : nil)
        let count = sequence ? frames.times(in: project).count : 1
        let problem = warning(for: frames, count: count)
        let time = rate.floor(model.player.time).clamped(.zero, max(.zero, project.duration - rate.frame))
        let requested: ExportRange = sequence ? range : .range(.init(start: time, duration: rate.frame))
        return ScrollView {
            VStack(spacing: 10) {
                if !recordingReviews.isEmpty {
                    ExportRecordingReview(model: model, reviews: $recordingReviews)
                }
                HStack(spacing: 5) {
                    mode("One frame", many: false)
                    mode("Frame sequence", many: true)
                }
                if sequence {
                    LabeledContent("Include") {
                        Picker("Include", selection: $range) {
                            Text("Whole timeline").tag(ExportRange.whole)
                            if let marks = model.markedRange { Text("In to Out").tag(ExportRange.range(marks)) }
                            if let clip = model.selectedClip { Text("Clip time span").tag(ExportRange.clip(clip.id)) }
                        }
                        .labelsHidden()
                    }
                    .frame(minHeight: 44)
                    if let span = range.resolve(in: project) {
                        LabeledContent("Range", value: "\(rate.timecode(span.start)) – \(rate.timecode(span.end))")
                            .font(.footnote.monospacedDigit())
                    }
                    HStack {
                        Text("One frame every")
                        Spacer()
                        TextField("Seconds", text: $interval)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .padding(.horizontal, 10)
                            .frame(width: 90, height: 44)
                            .background(.white.opacity(0.07), in: .rect(cornerRadius: 5))
                            .accessibilityLabel("Seconds between frames")
                        Text("s")
                    }
                    Toggle("Include contact sheet", isOn: $sheet).frame(minHeight: 44)
                    if sheet {
                        Stepper("Columns · \(columns)", value: $columns, in: 1...12).frame(minHeight: 44)
                    }
                } else {
                    LabeledContent("Playhead", value: rate.timecode(time)).monospacedDigit()
                }
                Divider()
                picture(still, project: project.settings)
                if sequence && count == FrameSequenceSettings.maxFrames {
                    Text("Only the first \(count) images will export. Increase the interval to cover a longer range.")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            .pickerStyle(.menu)
            .padding()
        }
        .loadRecordingReviews(model, scope: .init(range: requested, audio: false, openSequence: true),
                              into: $recordingReviews)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            VStack {
                if let message = problem ?? error { Text(message).font(.footnote).foregroundStyle(.orange) }
                Button {
                    start(sequence ? frames : nil, expected: count, time: time)
                } label: {
                    Text(sequence && count > 1 ? "Export \(count) frames" : "Export frame")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(sky.opacity(0.20), in: .rect(cornerRadius: 5))
                }
                .disabled(problem != nil || !model.isOpen || model.isImporting)
            }
            .padding(.horizontal).padding(.vertical, 8)
            .background(.bar)
        }
    }

    @ViewBuilder
    private func picture(_ still: Binding<StillExportSettings>, project: ProjectSettings) -> some View {
        LabeledContent("Format") {
            Picker("Image format", selection: still.format) {
                ForEach(model.stillFormats) { Text($0.title).tag($0) }
            }
            .labelsHidden()
        }
        .frame(minHeight: 44)
        LabeledContent("Size") {
            Picker("Image size", selection: still.resolution) {
                Text("Project size").tag(ExportResolution.project)
                ForEach([160, 320, 640, 1280, 1920], id: \.self) { edge in
                    let portrait = project.height > project.width
                    let size = ExportResolution.custom(width: portrait ? 0 : edge, height: portrait ? edge : 0)
                    let pixels = size.size(projectWidth: project.width, projectHeight: project.height)
                    Text("\(pixels.width) × \(pixels.height)").tag(size)
                }
            }
            .labelsHidden()
        }
        .frame(minHeight: 44)
        if still.wrappedValue.format.isLossy {
            LabeledContent("Quality", value: still.wrappedValue.quality.formatted(.percent))
            Slider(value: still.quality, in: 0...1, step: 0.01)
                .accessibilityLabel("Image quality").frame(minHeight: 44)
        }
    }

    private func mode(_ label: String, many: Bool) -> some View {
        Button {
            sequence = many
            error = nil
        } label: {
            Text(label).font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(sequence == many ? sky.opacity(0.20) : .white.opacity(0.06), in: .rect(cornerRadius: 5))
        }
        .accessibilityAddTraits(sequence == many ? .isSelected : [])
    }

    private func warning(for frames: FrameSequenceSettings, count: Int) -> String? {
        guard sequence else { return nil }
        if seconds == nil { return "Enter an interval of 0.1 to 86,400 seconds." }
        if count == 0 { return "Choose a range with at least one frame." }
        guard let across = frames.contactSheetColumns else { return nil }
        // The renderer retains every decoded frame while drawing the composite. Budget both surfaces.
        let size = frames.still.size(for: model.project.settings)
        let gap = max(2, size.width / 80)
        let x = min(across, count)
        let y = (count + x - 1) / x
        let width = x * (size.width + gap) + gap
        let height = y * (size.height + gap) + gap
        if width * height > 16_000_000 || max(width, height) > 16_384 {
            return "This contact sheet is too large. Reduce the image size or increase the interval."
        }
        return nil
    }

    private func start(_ frames: FrameSequenceSettings?, expected: Int, time: EditorCore.Time) {
        guard work == nil else { return }
        error = nil
        progress = 0
        cancelling = false
        model.player.pause()
        work = Task { @MainActor in
            defer { work = nil }
            do {
                if let frames {
                    var urls = try await model.exportFrames(frames) { progress = $0 }
                    try Task.checkCancellation()
                    if frames.contactSheetColumns != nil, urls.count == expected + 1 {
                        contact = urls.removeLast()
                    }
                    images = urls
                } else {
                    let url = try await model.exportStill(at: time, settings: single)
                    try Task.checkCancellation()
                    images = [url]
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct StillResults: View {
    @ObservedObject var model: EditorModel
    let images: [URL]
    let contact: URL?
    let missingSheet: Bool
    @Binding var saving: Bool
    let reset: () -> Void
    @State private var sheetOnly = true
    @State private var saved: Set<URL> = []
    @State private var error: String?

    var body: some View {
        let urls = contact.map { sheetOnly ? [$0] : images + [$0] } ?? images
        let remaining = urls.filter { !saved.contains($0) }
        return ScrollView {
            VStack(spacing: 12) {
                Label("Export complete", systemImage: "checkmark.circle").font(.headline)
                if missingSheet {
                    Text("Only the frames are ready. Try a smaller size for the sheet.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if contact != nil {
                    Toggle("Contact sheet only", isOn: $sheetOnly).frame(minHeight: 44)
                }
                Text("\(urls.count) selected").font(.footnote).foregroundStyle(.secondary)
                ShareLink(items: urls, preview: { _ in SharePreview("Still image") }) {
                    Label("Share images", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.white.opacity(0.08), in: .rect(cornerRadius: 5))
                }
                Button(remaining.isEmpty ? "Saved to Photos" : "Save to Photos") {
                    saving = true
                    error = nil
                    Task { @MainActor in
                        defer { saving = false }
                        do {
                            try await model.saveImagesToPhotos(remaining)
                            saved.formUnion(remaining)
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .frame(minHeight: 44)
                .disabled(remaining.isEmpty)
                if saving { ProgressView("Saving…") }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
                Text("Save a copy before leaving. The next export replaces the temporary images.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Back to settings", action: reset).frame(minHeight: 44)
            }
            .padding()
            .disabled(saving)
        }
    }
}
