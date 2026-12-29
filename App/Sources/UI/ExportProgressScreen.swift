import SwiftUI

/// Direct exports live only as long as their job. The queue owns its own copies.
/// The engine checks file metadata off the main thread, even for large movies.
struct DirectExportFile: Equatable {
    let url: URL
    private let revision: MediaFileIdentity

    @MainActor
    static func available(for job: ExportJob) async -> Self? {
        guard let url = job.shareURL, let revision = await job.temporaryExport?.verified(url) else { return nil }
        return Self(url: url, revision: revision)
    }
}

struct ExportProgressScreen: View {
    @ObservedObject var job: ExportJob
    let previous: DirectExportFile?
    let editSettings: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var file: DirectExportFile?
    @State private var unavailable = false
    @State private var checkingCopy = false
    @State private var copying = false
    @Environment(\.dismiss) private var dismiss
    @State private var cancelling = false
    @State private var saving = false
    @State private var saveError: String?

    private var busy: Bool { job.state.isRunning || saving || checkingCopy || copying }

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
                    if unavailable {
                        retry("This temporary file is no longer available. Export again to save a copy.")
                    } else if let file {
                        completed(file.url)
                    } else {
                        ProgressView("Checking export…")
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
                ToolbarItem(placement: previous == nil ? .confirmationAction : .cancellationAction) {
                    Button(previous == nil ? "Done" : "Back") {
                        if previous == nil { dismiss() } else { editSettings() }
                    }
                    .frame(minWidth: 44, minHeight: 44).disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $copying) {
            if let file { ArchiveCopyPicker(url: file.url, isPresented: $copying) }
        }
        .task(id: checkingCopy) {
            guard checkingCopy else { return }
            defer { checkingCopy = false }
            let current = await DirectExportFile.available(for: job)
            guard !Task.isCancelled, phase == .active else { return }
            if let current, current == file { copying = true } else { unavailable = true }
        }
        .task(id: phase == .active && !copying && !saving ? job.shareURL : nil) {
            guard phase == .active, !copying, !saving, job.state == .finished else { return }
            let current = await DirectExportFile.available(for: job)
            guard !Task.isCancelled else { return }
            // Recheck the same file after a trip to Settings or Files.
            let expected = file ?? previous
            if let current, expected == nil || expected == current {
                file = current
            } else {
                unavailable = true
            }
        }
    }

    private func completed(_ url: URL) -> some View {
        Section {
            Button { checkingCopy = true } label: {
                Label("Save to Files", systemImage: "folder").frame(minHeight: 44)
            }
            if job.kind != .audio {
                Button(action: save) {
                    Label(saveLabel, systemImage: job.savedToPhotos ? "checkmark" : "photo")
                        .frame(minHeight: 44)
                }
                .disabled(job.savedToPhotos)
                if let saveError {
                    Text(saveError).foregroundStyle(.orange)
                }
            }
            ShareLink(item: url) {
                Label(shareLabel, systemImage: "square.and.arrow.up").frame(minHeight: 44)
            }
        } header: {
            Text(previous == nil ? "Export complete" : "Last export")
        } footer: {
            if previous != nil {
                Text("This copy does not include edits made after export.")
            }
            Text("Save a copy before closing this project or starting another export.")
        }
        .disabled(saving || checkingCopy)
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
