import Combine
import EditorCore
import SwiftUI
import UniformTypeIdentifiers

// Files may deliver a URL before the library has launched or while another project
// is open. Keep each window's imports in order without replacing the live editor.
@MainActor
final class ArchiveInbox: ObservableObject {
    enum Source: Sendable {
        case file(URL)
        case cloud(CloudArchives.Item)
    }

    private var session: AppSession?
    private struct Pending {
        let source: Source
        let revision: Task<MediaFileIdentity?, Never>
    }
    private var pending: [Pending] = []
    private var active: UUID?
    private var work: Task<Void, Never>?
    @Published private(set) var cancelling = false
    @Published private(set) var percent: Int?
    @Published private(set) var notices: [String] = []

    func connect(_ session: AppSession) {
        self.session = session
        startNext()
    }

    func receive(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == ProjectArchive.fileExtension else { return }
        enqueue(.file(url))
    }

    func enqueue(_ source: Source) {
        // Capture while this selection is fresh, even if another archive
        // is still unpacking or the project library hasn't launched yet.
        let revision = Task.detached(priority: .userInitiated) { () -> MediaFileIdentity? in
            switch source {
            case .file(let url): return MediaImportStorage.selectedRevision(url)
            case .cloud(let item): return item.isDownloaded ? MediaImportStorage.selectedRevision(item.url) : nil
            }
        }
        pending.append(Pending(source: source, revision: revision))
        startNext()
    }

    func cancelCurrent() {
        guard let work, !cancelling else { return }
        cancelling = true
        work.cancel()
    }

    func dismissNotice() {
        if !notices.isEmpty { notices.removeFirst() }
    }

    private func startNext() {
        guard let session, active == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        let id = UUID()
        active = id
        percent = 0
        let update: @MainActor (Double) -> Void = { [weak self] value in
            guard let self, self.active == id, value.isFinite else { return }
            // Only update the import that owns this progress bar.
            let step = Int(max(0, min(1, value)) * 100)
            if step > (self.percent ?? 0) { self.percent = step }
        }
        work = Task {
            do {
                try Task.checkCancellation()
                let result: ArchiveImport
                let expected = await withTaskCancellationHandler { await next.revision.value } onCancel: {
                    next.revision.cancel()
                }
                try Task.checkCancellation()
                switch next.source {
                case .file(let url):
                    result = try await session.importArchive(url: url, expected: expected, progress: update)
                case .cloud(let item):
                    result = try await session.importCloudArchive(item, expected: expected, progress: update)
                }
                var lines = ["Added “\(result.name)” to Projects."] + result.notes
                if !result.unlinked.isEmpty { lines.append("Open the project menu and choose Relink media.") }
                notices.append(lines.joined(separator: " "))
            } catch is CancellationError {
                // Wait for the staging folder to be removed before starting the next file.
            } catch {
                notices.append("Couldn’t open archive. " + error.localizedDescription)
            }
            work = nil
            cancelling = false
            active = nil
            percent = nil
            startNext()
        }
    }
}

struct ArchiveStatus: View {
    @ObservedObject var inbox: ArchiveInbox

    var body: some View {
        if let percent = inbox.percent {
            HStack {
                Text(inbox.cancelling ? "Cancelling…" : "Opening archive").font(.footnote.weight(.medium))
                if percent == 0 { ProgressView() }
                else {
                    ProgressView(value: Double(percent), total: 100)
                        .accessibilityLabel("Archive progress")
                }
                Button { inbox.cancelCurrent() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Cancel archive import")
                .disabled(inbox.cancelling)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 12)
            .background(.regularMaterial)
        } else if let message = inbox.notices.first {
            HStack(spacing: 8) {
                ViewThatFits(in: .vertical) {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    ScrollView { Text(message).frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxWidth: .infinity, maxHeight: 88, alignment: .leading)
                Button { inbox.dismissNotice() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Dismiss archive message")
            }
            .font(.footnote)
            .padding(.leading, 14)
            .background(Color(red: 0.13, green: 0.16, blue: 0.21))
        }
    }
}

struct OpenArchiveButton: View {
    let session: AppSession
    @EnvironmentObject private var inbox: ArchiveInbox
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Image(systemName: "archivebox").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Open archive")
        .sheet(isPresented: $presented) {
            ArchivePicker(session: session) { source in
                presented = false
                inbox.enqueue(source)
            }
        }
    }
}

private struct ArchivePicker: View {
    let session: AppSession
    let choose: (ArchiveInbox.Source) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var error: String?
    @State private var cloud: [CloudArchives.Item]?
    @State private var loading = false
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("Each .destinova archive opens as a new project on this device. Existing projects stay unchanged.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button { picking = true } label: {
                        Label("Choose archive in Files", systemImage: "folder")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(sky.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
                    if let cloud {
                        Text("ICLOUD DRIVE").font(.caption2.weight(.semibold))
                            .tracking(1).foregroundStyle(.secondary).padding(.top, 12)
                            .accessibilityAddTraits(.isHeader)
                        if cloud.isEmpty {
                            Text("No archives in the Destinova Studio folder yet.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(cloud) { item in
                            Button { choose(.cloud(item)) } label: {
                                HStack {
                                    Image(systemName: item.isDownloaded ? "archivebox" : "icloud.and.arrow.down")
                                        .foregroundStyle(sky)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).font(.subheadline.weight(.medium))
                                        if let date = item.modified {
                                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 52)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Import \(item.name) from iCloud Drive")
                        }
                    }
                    if loading { ProgressView().accessibilityLabel("Checking iCloud Drive") }
                }
                .padding(14)
            }
            .refreshable { await loadCloud() }
            .task { await loadCloud() }
            .navigationTitle("Open archive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.frame(minHeight: 44)
                }
            }
            .background(Color(red: 0.106, green: 0.118, blue: 0.149))
            .fileImporter(isPresented: $picking, allowedContentTypes: [ProjectArchiver.contentType]) { result in
                switch result {
                case .success(let url): choose(.file(url))
                case .failure(let failure): error = failure.localizedDescription
                }
            }
        }
        .tint(sky)
        .preferredColorScheme(.dark)
    }

    @MainActor private func loadCloud() async {
        guard !loading, !ProcessInfo.processInfo.arguments.contains("-demo") else { return }
        loading = true
        defer { loading = false }
        do {
            let items = try await session.availableCloudArchives()
            guard !Task.isCancelled else { return }
            cloud = items
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            cloud = nil
            self.error = "Couldn’t read iCloud Drive. Pull down to retry or choose an archive in Files."
        }
    }
}
