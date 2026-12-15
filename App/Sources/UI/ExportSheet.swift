import SwiftUI

struct ExportSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var exporter: Exporter
    @Environment(\.dismiss) private var dismiss
    @State private var quality = Exporter.Quality.h264
    @State private var job: Task<Void, Never>?
    @State private var cancelling = false
    @State private var movie: URL?
    @State private var message: String?

    var body: some View {
        let project = model.project
        let settings = project.settings
        NavigationStack {
            Form {
                Section(project.name) {
                    LabeledContent("Picture", value: "\(settings.width) × \(settings.height)")
                    LabeledContent("Frame rate", value: settings.frameRate.framesPerSecond.formatted(
                        .number.precision(.fractionLength(0...3))) + " fps")
                    LabeledContent("Duration", value: settings.frameRate.timecode(project.duration))
                        .monospacedDigit()
                }
                if let movie {
                    Section {
                        ShareLink(item: movie) {
                            Label("Share or save video", systemImage: "square.and.arrow.up")
                                .frame(minHeight: 44)
                        }
                    } header: {
                        Text("Export complete")
                    } footer: {
                        Text("Save a copy before closing. The next export replaces this temporary video.")
                    }
                } else if job != nil {
                    Section {
                        ProgressView(value: exporter.isExporting ? exporter.progress : 0) {
                            Text(cancelling ? "Cancelling…" : "Exporting video…")
                        } currentValueLabel: {
                            Text((exporter.isExporting ? exporter.progress : 0).formatted(.percent.precision(.fractionLength(0))))
                        }
                        Button("Cancel export", role: .cancel) {
                            cancelling = true
                            job?.cancel()
                            exporter.cancel()
                        }
                        .disabled(cancelling)
                    }
                } else {
                    Section("MP4 format") {
                        Picker("Encoding", selection: $quality) {
                            ForEach(Exporter.Quality.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Section {
                        Button(action: renderMovie) {
                            Label("Start export", systemImage: "film")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(project.isEmpty || model.isImporting)
                        if let message { Text(message).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("Export video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(job != nil)
                }
            }
        }
        .interactiveDismissDisabled(job != nil)
    }

    private func renderMovie() {
        guard job == nil else { return }
        message = nil
        cancelling = false
        job = Task { @MainActor in
            defer { job = nil }
            do {
                let url = try await model.export(quality: quality)
                try Task.checkCancellation()
                movie = url
            } catch {
                if Task.isCancelled || error is CancellationError {
                    message = "Export cancelled. You can start again."
                } else {
                    message = "Export failed. \(error.localizedDescription)"
                }
            }
        }
    }
}
