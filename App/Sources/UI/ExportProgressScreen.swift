import SwiftUI

struct ExportProgressScreen: View {
    @ObservedObject var job: ExportJob
    let editSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cancelling = false
    @State private var saving = false
    @State private var saveError: String?

    private var busy: Bool { job.state.isRunning || saving }

    var body: some View {
        NavigationStack {
            Form {
                switch job.state {
                case .preparing, .exporting:
                    Section {
                        ProgressView(value: job.progress) {
                            Text(status)
                        } currentValueLabel: {
                            Text(job.progress.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit()
                        }
                        if let seconds = job.secondsLeft, !job.isPaused, !cancelling {
                            let remaining = Duration.seconds(seconds.rounded(.up))
                            Text("About \(remaining.formatted(.time(pattern: .minuteSecond))) left")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        Button("Cancel export", role: .cancel) {
                            cancelling = true
                            job.cancel()
                        }
                        .frame(minHeight: 44)
                        .disabled(cancelling)
                    }
                case .finished:
                    Section {
                        if job.kind != .audio {
                            Button(action: save) {
                                Label(saveLabel, systemImage: job.savedToPhotos ? "checkmark" : "photo")
                                    .frame(minHeight: 44)
                            }
                            .disabled(saving || job.savedToPhotos)
                            if let saveError {
                                Text(saveError).foregroundStyle(.orange)
                            }
                        }
                        if let url = job.shareURL {
                            ShareLink(item: url) {
                                Label(shareLabel,
                                      systemImage: "square.and.arrow.up")
                                    .frame(minHeight: 44)
                            }
                            .disabled(saving)
                        }
                    } header: {
                        Text("Export complete")
                    } footer: {
                        Text("Save a copy before closing. The next export replaces the temporary file.")
                    }
                case .cancelled:
                    retry("Export cancelled.")
                case .failed(let reason):
                    retry(reason)
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minHeight: 44).disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private var status: String {
        if cancelling { return "Cancelling…" }
        if job.isPaused { return "Paused. Return to the app to resume." }
        if job.state == .preparing { return "Preparing…" }
        switch job.kind {
        case .video: return "Exporting video…"
        case .audio: return "Exporting audio…"
        case .animated: return "Exporting animated image…"
        }
    }

    private var shareLabel: String {
        switch job.kind {
        case .video: return "Share or save video"
        case .audio: return "Share or save audio"
        case .animated: return "Share or save animated image"
        }
    }

    private func retry(_ message: String) -> some View {
        Section {
            Text(message)
            Button("Back to settings", action: editSettings).frame(minHeight: 44)
        }
    }

    private var saveLabel: String {
        if job.savedToPhotos { return "Saved to Photos" }
        return saving ? "Saving…" : "Save to Photos"
    }

    private func save() {
        guard !saving, !job.savedToPhotos else { return }
        saving = true
        saveError = nil
        Task { @MainActor in
            defer { saving = false }
            do { try await job.saveToPhotos() }
            catch { saveError = error.localizedDescription }
        }
    }
}
