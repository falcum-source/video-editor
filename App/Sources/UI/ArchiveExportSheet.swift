import EditorCore
import SwiftUI

struct ArchiveExportSheet: View {
    let session: AppSession
    let project: ProjectSummary
    @Environment(\.dismiss) private var dismiss
    @State private var mode = ArchiveMediaMode.all
    @State private var seconds = 1
    @State private var cloudAvailable = false
    @State private var archive: ArchiveExport?
    @State private var savedName: String?
    @State private var omitted = 0
    @State private var issue: String?
    @State private var operation: UUID?
    @State private var percent = 0

    // ProjectArchiver keeps just one temporary archive. Keep another window from
    // starting an export while this one is running or its share link is visible.
    private final class Slot {}
    @MainActor private static weak var active: Slot?
    @State private var slot = Slot()

    private static let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private static let card = Color(red: 0.137, green: 0.153, blue: 0.196)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(project.name).font(.headline)
                    if operation != nil {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(percent == 100 ? "Finishing…" : "Preparing archive…")
                        } currentValueLabel: {
                            Text("\(percent)%").monospacedDigit()
                        }
                    } else if let archive {
                        ready(archive)
                    } else if let savedName {
                        Label("Saved to iCloud Drive", systemImage: "checkmark.icloud")
                            .foregroundStyle(Self.sky)
                        Text("Destinova Studio / \(savedName)")
                        Text("iCloud handles the upload. Your live project stays on this device.")
                            .foregroundStyle(.secondary)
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
        .task {
            guard !ProcessInfo.processInfo.arguments.contains("-demo") else { return }
            cloudAvailable = await session.cloudArchivesAvailable()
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
                Text("Relink media after opening. The project still includes supporting files such as transcripts.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Includes all available media, even files outside the timeline.")
                    .foregroundStyle(.secondary)
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button { start(cloud: false) } label: {
                action("Prepare for sharing", symbol: "archivebox")
            }
            if cloudAvailable {
                Button { start(cloud: true) } label: {
                    action("Save to iCloud Drive", symbol: "icloud.and.arrow.up")
                }
                Text("To review missing files and trim warnings before saving, choose Prepare for sharing.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func ready(_ result: ArchiveExport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(result.url.lastPathComponent, systemImage: "doc.zipper").foregroundStyle(Self.sky)
            Text("Save a copy before closing. The next export replaces this temporary file.")
                .foregroundStyle(.secondary)
            ShareLink(item: result.url) {
                action("Share or save to Files", symbol: "square.and.arrow.up")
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

    @MainActor private func start(cloud: Bool) {
        guard operation == nil else { return }
        guard Self.active == nil else {
            issue = "Finish sharing the archive in the other window first."
            return
        }
        Self.active = slot
        let id = UUID()
        operation = id
        issue = nil
        percent = 0
        let options = ArchiveOptions(media: mode, handle: Time(flicks: Int64(seconds) * Time.perSecond))
        let progress: @MainActor (Double) -> Void = { value in
            let next = Int(min(1, max(0, value)) * 100)
            if operation == id, next > percent { percent = next }
        }
        Task { @MainActor in
            defer {
                operation = nil
                if archive == nil { Self.active = nil }
            }
            do {
                if cloud {
                    // NEEDS ENGINE: an atomic, no-overwrite save that also returns the export notes.
                    let name = ProjectArchive.fileName(for: project.name)
                    let existing = await session.cloudArchives()
                    guard session.store.summary(project.id)?.name == project.name else {
                        issue = "This project changed. Close this sheet and select it again."
                        return
                    }
                    if existing.contains(where: { $0.url.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }) {
                        issue = "An archive with this name exists in iCloud Drive. Prepare for sharing, then save to Files under a new name."
                        return
                    }
                    let url = try await session.saveArchiveToCloud(project.id, options: options, progress: progress)
                    savedName = url.lastPathComponent
                } else {
                    let result = try await session.exportArchive(project.id, options: options, progress: progress)
                    omitted = result.manifest.media.reduce(0) { $1.isIncluded ? $0 : $0 + 1 }
                    archive = result
                }
            } catch is CancellationError {
                issue = "Export cancelled. You can try again."
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
