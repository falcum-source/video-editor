import EditorCore
import SwiftUI

struct ExportQueueScreen: View {
    @ObservedObject var runner: ExportQueueRunner
    @State private var stopping: ExportQueueRunner.Action?
    @State private var clearing: Set<ExportQueueRunner.Action>?
    @State private var reversedWords = Set<UUID>()

    var body: some View {
        List {
            Section {
                if let warning = runner.persistenceWarning ?? runner.destinationWarning {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        if runner.canRetrySave {
                            Button { runner.retrySave() } label: {
                                Label("Retry save", systemImage: "arrow.clockwise")
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if runner.queue.isPaused || runner.queue.items.contains(where: { $0.status.isPending }) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(runner.queue.isPaused ? "Queue paused" : "Batch progress").font(.headline)
                            Spacer()
                            Text(runner.overallProgress, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                        ProgressView(value: runner.overallProgress).tint(Studio.sky)
                        Button {
                            if runner.queue.isPaused { runner.resume() } else { runner.pause() }
                        } label: {
                            Label(runner.queue.isPaused ? "Resume queue" : "Pause after current export",
                                  systemImage: runner.queue.isPaused ? "play.fill" : "pause.fill")
                                .frame(minHeight: 44)
                        }
                    }
                }
                if runner.queue.items.isEmpty {
                    ContentUnavailableView("No exports queued", systemImage: "tray",
                        description: Text("Choose Add to queue in video export settings."))
                }
            } footer: {
                Text("Queued videos keep the original edit. Later bleeps or blurs won’t apply. Keep the project and media available. Finished files appear in Files under Exports.")
            }

            ForEach(runner.queue.items) { item in
                row(item)
                    .moveDisabled(item.status != .waiting)
            }
            .onMove { offsets, destination in
                runner.move(fromOffsets: offsets, toOffset: destination)
            }

            if runner.queue.items.contains(where: { $0.status.isDone }) {
                Button("Clear history") {
                    clearing = Set(runner.queue.items.filter { $0.status.isDone }.map { runner.action(for: $0) })
                }
                    .frame(minHeight: 44)
                    .confirmationDialog("Clear completed, failed and cancelled jobs? Files will stay in Exports.",
                                        isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                                        titleVisibility: .visible, presenting: clearing) { reviewed in
                        Button("Clear history", role: .destructive) { runner.removeDone(reviewed) }
                    }
            }
        }
        .navigationTitle("Export queue")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if runner.queue.waiting.count > 1 { EditButton() } }
        .onAppear { runner.startIfNeeded() }
        .alert("Cancel this export?", isPresented: Binding(get: { stopping != nil },
            set: { if !$0 { stopping = nil } }), presenting: stopping) { item in
            Button("Cancel export", role: .destructive) { runner.cancel(item) }
            Button("Keep export", role: .cancel) {}
        } message: { item in Text(item.label) }
    }

    private func row(_ item: ExportQueueItem) -> some View {
        let target = runner.action(for: item)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.projectName).font(.headline).lineLimit(1)
                    Text(item.title).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if item.status.isPending {
                    Button { stopping = target } label: {
                        Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                    }.accessibilityLabel("Cancel export of " + item.projectName)
                } else {
                    Menu {
                        Button("Queue again", systemImage: "arrow.clockwise") { runner.retry(target) }
                        Button("Remove from list", systemImage: "minus.circle") { runner.remove(target) }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }.accessibilityLabel("Options for " + item.projectName)
                }
            }
            if item.snapshot == nil, item.settings.audio != .none {
                Label("No saved timeline to check. Listen for audible words before sharing.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if reversedWords.contains(item.id) {
                Label("Reverse can leave words audible. Check before sharing. Change Auto censor in the project and queue a new export to update it.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            switch item.status {
            case .waiting: Label("Waiting", systemImage: "clock")
            case .running:
                ProgressView(value: item.progress) {
                    Text(item.pass > 1 ? "Adjusting file size" : "Exporting")
                } currentValueLabel: {
                    Text(item.progress, format: .percent.precision(.fractionLength(0)))
                }
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            case .cancelled: Label("Cancelled", systemImage: "stop.circle")
            case .finished(let name):
                if let file = runner.publishedFile(for: item) {
                    VerifiedShareButton(files: [file]) {
                        Label(name, systemImage: "square.and.arrow.up").frame(minHeight: 44)
                    }
                } else {
                    Label("File moved or unverified", systemImage: "questionmark.folder")
                }
            }
        }
        .font(.footnote)
        .buttonStyle(.borderless)
        .task(id: item.id) {
            guard item.settings.audio != .none, let snapshot = item.snapshot else { return }
            let range = item.settings.range
            let risk = await Task.detached(priority: .utility) {
                ReverseSpeech.first(in: snapshot, range: range) != nil
            }.value
            if risk && !Task.isCancelled { reversedWords.insert(item.id) }
        }
    }
}
