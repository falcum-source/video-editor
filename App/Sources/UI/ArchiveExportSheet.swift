import EditorCore
import SwiftUI
import UIKit

struct ArchiveExportSheet: View {
    let session: AppSession
    let project: ProjectSummary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode = ArchiveMediaMode.all
    @State private var seconds = 1
    @State private var savingCopy = false
    @State private var cloudAvailable = false
    @State private var savedToCloud = false
    @State private var archive: ArchiveExport?
    @State private var omitted = 0
    @State private var issue: String?
    @State private var operation: UUID?
    @State private var percent = 0

    @State private var work: Task<Void, Never>?
    @State private var cancelling = false

    private static let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private static let card = Color(red: 0.137, green: 0.153, blue: 0.196)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(project.name).font(.headline)
                    if operation != nil {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(cancelling ? "Cancelling…" : percent == 100 ? "Finishing…" : "Preparing archive…")
                        } currentValueLabel: {
                            Text("\(percent)%").monospacedDigit()
                        }
                        Button {
                            cancelling = true
                            work?.cancel()
                        } label: {
                            Text("Cancel export").frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .disabled(cancelling)
                    } else if let archive {
                        ready(archive)
                    } else {
                        options
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .background(Color(red: 0.106, green: 0.118, blue: 0.149))
            .navigationTitle("Export archive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(operation != nil)
                }
            }
        }
        .interactiveDismissDisabled(operation != nil)
        .preferredColorScheme(.dark)
        .tint(Self.sky)
        .task(id: scenePhase) {
            guard scenePhase == .active, !ProcessInfo.processInfo.arguments.contains("-demo") else { return }
            let available = await session.cloudArchivesAvailable()
            if !Task.isCancelled { cloudAvailable = available }
        }
    }

    private var options: some View {
        Group {
            Text("Save an editable .destinova file. Version history stays on this device.")
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                ForEach(ArchiveMediaMode.allCases) { choice in
                    Button { mode = choice } label: {
                        HStack {
                            Image(systemName: choice == mode ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(Self.sky)
                            Text(choice.title)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(choice == mode ? Self.sky.opacity(0.18) : Self.card,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(choice.title)
                    .accessibilityAddTraits(choice == mode ? .isSelected : [])
                }
            }
            if mode == .trimmed {
                Stepper(value: $seconds, in: 0...30) {
                    Text("Extra on each side · \(seconds) s").monospacedDigit()
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("archive.handles")
                Text("Keeps each used file from its first to last use, plus the extra time. Pictures and files that can’t be trimmed stay whole.")
                    .foregroundStyle(.secondary)
            } else if mode == .none {
                Text("Relink the original recordings after opening.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Includes all available media, even files outside the timeline.")
                    .foregroundStyle(.secondary)
            }
            disclosure(mode)
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button { start(toCloud: false) } label: {
                action("Prepare for sharing", symbol: "archivebox")
            }
            if cloudAvailable {
                Button { start(toCloud: true) } label: {
                    action("Save to iCloud Drive", symbol: "icloud.and.arrow.up")
                }
            }
        }
    }

    private func disclosure(_ media: ArchiveMediaMode) -> some View {
        let warning = media == .none
            ? "Transcripts, thumbnails and reversed speech can reveal private content. Relinking restores the originals."
            : "Recipients can recover original footage, every microphone and transcript text. Share a rendered video to keep bleeps and blurs."
        return Label(warning, systemImage: "exclamationmark.shield")
            .font(.footnote)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(warning)
            .accessibilityIdentifier("archive.privacy")
    }

    private func ready(_ result: ArchiveExport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(result.url.lastPathComponent, systemImage: "doc.zipper").foregroundStyle(Self.sky)
            Text(savedToCloud
                 ? "Saved in the iCloud Drive folder. Sync may still be in progress."
                 : "Save this temporary archive in Files before closing. Choose iCloud Drive there if available.")
                .foregroundStyle(.secondary)
            disclosure(result.manifest.mediaMode)
            if savedToCloud {
                let file = PublishedFile(url: result.url, token: result.publishedToken ?? "")
                VerifiedShareButton(files: [file], saveCopy: true) {
                    action("Save a copy", symbol: "folder")
                }
                VerifiedShareButton(files: [file]) {
                    action("Share archive", symbol: "square.and.arrow.up")
                }
            } else {
                Button { savingCopy = true } label: {
                    action("Save a copy", symbol: "folder")
                }
                .sheet(isPresented: $savingCopy) {
                    ArchiveCopyPicker(url: result.url, isPresented: $savingCopy)
                }
                ShareLink(item: result.url) {
                    action("Share archive", symbol: "square.and.arrow.up")
                }
            }
            if mode == .none {
                Text("Media will need to be relinked.").foregroundStyle(.secondary)
            } else if omitted > 0 {
                Text("Media files to relink after opening · \(omitted)").foregroundStyle(.orange)
            }
            ForEach(result.notes.indices, id: \.self) { index in
                Label(result.notes[index], systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func action(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Self.sky.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
    }

    @MainActor private func start(toCloud: Bool) {
        guard operation == nil, archive == nil else { return }
        cancelling = false
        let id = UUID()
        operation = id
        issue = nil
        percent = 0
        let options = ArchiveOptions(media: mode, handle: Time(flicks: Int64(seconds) * Time.perSecond))
        let progress: @MainActor (Double) -> Void = { value in
            let next = Int(min(1, max(0, value)) * 100)
            if operation == id, next > percent { percent = next }
        }
        work = Task { @MainActor in
            defer {
                operation = nil
                work = nil
            }
            do {
                try Task.checkCancellation()
                let result: ArchiveExport
                if toCloud {
                    result = try await session.saveArchiveToCloudWithDetails(project.id, options: options, progress: progress)
                } else {
                    result = try await session.exportArchive(project.id, options: options, progress: progress)
                }
                omitted = result.manifest.media.reduce(0) { $1.isIncluded ? $0 : $0 + 1 }
                savedToCloud = toCloud
                archive = result
            } catch CloudArchives.Failure.alreadyExists {
                issue = "An archive with this name already exists in iCloud Drive. Choose Prepare for sharing, then Save a copy to use another name."
            } catch CloudArchives.Failure.unavailable {
                cloudAvailable = false
                issue = CloudArchives.Failure.unavailable.localizedDescription
            } catch is CancellationError {
                issue = "Export cancelled. You can try again."
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

struct ArchiveCopyPicker: UIViewControllerRepresentable {
    let url: URL
    @Binding var isPresented: Bool

    func makeCoordinator() -> Coordinator { Coordinator(isPresented: $isPresented) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let isPresented: Binding<Bool>

        init(isPresented: Binding<Bool>) { self.isPresented = isPresented }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            isPresented.wrappedValue = false
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            isPresented.wrappedValue = false
        }
    }
}
