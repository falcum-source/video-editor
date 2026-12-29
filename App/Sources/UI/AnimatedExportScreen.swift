import EditorCore
import SwiftUI

struct AnimatedExportScreen: View {
    @ObservedObject var model: EditorModel
    @Binding var job: ExportJob?
    @State private var recordingReviews: [RecordingReview] = []
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var settings: AnimatedExportSettings
    private let formats: [AnimatedImageFormat]

    init(model: EditorModel, range: ExportRange, job: Binding<ExportJob?>) {
        self.model = model
        _job = job
        let available = model.animatedFormats
        formats = available
        // Animation renders the whole project. Marks and clips inside an open nested sequence use a different clock.
        let span: ExportRange = model.timelinePath.isEmpty ? range : .whole
        _settings = State(initialValue: AnimatedExportSettings(format: available.first ?? .gif, range: span))
    }

    var body: some View {
        Group {
            if formats.isEmpty {
                ContentUnavailableView("Animated export unavailable", systemImage: "photo.on.rectangle.angled",
                                       description: Text("This device can’t write animated images."))
            } else {
                Form {
                    if !recordingReviews.isEmpty {
                        ExportRecordingReview(model: model, reviews: $recordingReviews)
                    }
                    Section {
                        Picker("Format", selection: $settings.format) {
                            ForEach(formats) { format in Text(format.title).tag(format) }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("Animation format")
                        rangePicker
                    } footer: {
                        if model.timelinePath.isEmpty {
                            Text("Animated images include every visible track in the chosen time span and have no sound.")
                        } else {
                            Text("Animated images use the main project timeline. Close the nested sequence to select a range.")
                        }
                    }
                    Section("Picture") {
                        dimensions
                        VStack(spacing: 0) {
                            LabeledContent("Frame rate", value: "\(Int(settings.fps)) fps")
                            Slider(value: $settings.fps, in: AnimatedExportSettings.fpsRange, step: 1)
                                .frame(minHeight: 44)
                                .accessibilityLabel("Animation frame rate")
                                .accessibilityValue("\(Int(settings.fps)) fps")
                        }
                        // Keep the action reachable when the warning fills a short screen.
                        if typeSize.isAccessibilitySize, let span = settings.range.resolve(in: model.rootProject),
                           limited(span) {
                            frameNotice
                        }
                        Stepper(value: $settings.loopCount, in: 0...65_535) {
                            Text(settings.loopCount == 0 ? "Loop forever" : "Loops · \(settings.loopCount)")
                        }
                        .accessibilityLabel("Loop count")
                        .accessibilityValue(settings.loopCount == 0 ? "Forever" : String(settings.loopCount))
                    }
                    Section {
                        Picker("Colour quality", selection: $settings.colorQuality) {
                            ForEach(AnimatedColorQuality.allCases) { quality in Text(quality.title).tag(quality) }
                        }
                        Toggle("Dithering", isOn: $settings.dithering)
                    } footer: {
                        Text("Dithering softens colour bands and can increase file size.")
                    }
                }
                .loadRecordingReviews(model, scope: .init(range: settings.range, audio: false), into: $recordingReviews)
                .environment(\.defaultMinListRowHeight, 44)
                .safeAreaInset(edge: .bottom, spacing: 0) { exportBar }
            }
        }
        .navigationTitle("Animated image")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var rangePicker: some View {
        Picker("Include", selection: $settings.range) {
            Text("Whole timeline").tag(ExportRange.whole)
            if let marks = model.markedRange, model.timelinePath.isEmpty {
                Text("In to Out").tag(ExportRange.range(marks))
            }
            if let clip = model.selectedClip, model.timelinePath.isEmpty {
                Text("Selected clip’s time span").tag(ExportRange.clip(clip.id))
            }
        }
    }

    private var dimensions: some View {
        let limits = AnimatedExportSettings.widthRange
        let size = settings.size(for: model.rootProject.settings)
        let pixels = Binding<Double>(get: { Double(settings.width) }, set: { settings.width = Int($0.rounded()) })
        return VStack(spacing: 0) {
            Stepper(value: $settings.width, in: limits) {
                Text("\(size.width) × \(size.height) px").monospacedDigit()
            }
            .accessibilityLabel("Width in pixels")
            .accessibilityValue(String(settings.width))
            Slider(value: pixels, in: Double(limits.lowerBound)...Double(limits.upperBound), step: 1)
                .frame(minHeight: 44)
                .accessibilityLabel("Animation width")
                .accessibilityValue("\(size.width) pixels")
        }
    }

    private func limited(_ span: EditorCore.TimeRange) -> Bool {
        // Match the first omitted frame's timestamp, including rounding to whole flicks.
        let next = Time(seconds: Double(AnimatedExportSettings.maxFrames) / settings.clampedFPS)
        return next < span.duration
    }

    private var frameNotice: some View {
        Text("Only the first \(AnimatedExportSettings.maxFrames) frames will export. Lower the frame rate or choose a shorter range.")
            .font(.footnote).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var exportBar: some View {
        let project = model.rootProject
        let limit = AnimatedExportSettings.maxFrames
        return VStack(spacing: 6) {
            if let span = settings.range.resolve(in: project) {
                // A resolved range always has a first frame. Build the frame list only once per slider tick.
                let bytes = settings.estimatedFileSize(project: project)
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                // The renderer stops at the frame cap even when the chosen range extends beyond it.
                let capped = limited(span)
                if capped && !typeSize.isAccessibilitySize { frameNotice }
                LabeledContent("Estimated size", value: size)
                    .fontWeight(.semibold)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Estimated size")
                    .accessibilityValue(size)
                    .accessibilityIdentifier("Animation estimate")
                let action = capped ? "Export first \(limit) frames" : "Export \(settings.format.title)"
                Button {
                    guard job == nil else { return }
                    job = model.exportAnimated(settings: settings)
                } label: {
                    Label(action, systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(Text(verbatim: action))
                .accessibilityIdentifier("animation.export")
                .disabled(model.isImporting || !model.isOpen)
            } else {
                Text(ExportSettingsError.emptyRange.localizedDescription).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}
