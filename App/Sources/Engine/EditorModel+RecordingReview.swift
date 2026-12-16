import EditorCore
import Foundation

struct RecordingReview: Identifiable {
    let source: RecordingReviews.Source
    let title: String
    let reason: String
    fileprivate let project: Project
    fileprivate let saved: RecordingReviews.Snapshot
    fileprivate let opened: MediaFileIdentity?
    let id = UUID()
    var available: Bool { opened != nil }
    var isAudio: Bool { source.treatment == .audio }
}

extension EditorModel {
    /// Derive a binding only from a real open asset. The file in Files may
    /// have been replaced even though its dimensions and track IDs survived.
    private func recordingRevision(_ source: RecordingReviews.Source) -> MediaFileIdentity? {
        guard let item = rootProject.mediaItem(source.media), item.fileName == source.name,
              let loaded = library.entry(item.id), loaded.canPlay(item),
              loaded.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
              source.treatment != .audio || loaded.matchesCensorTracks(of: item),
              source.treatment != .picture || loaded.video != nil,
              let token = loaded.fileIdentity, source.current(in: library.folder) == token else { return nil }
        return token
    }

    @MainActor
    func pendingRecordingReviews() -> [RecordingReview] {
        let project = rootProject
        var required = RecordingReviews.required(project, range: .init(start: .zero, duration: project.duration),
                                                  video: true, audio: true)
        // Export Still uses the open nested timeline rather than the root.
        if !timelinePath.isEmpty {
            let open = self.project
            required.formUnion(RecordingReviews.required(open, range: .init(start: .zero, duration: open.duration),
                                                         video: true, audio: false))
        }
        guard !required.isEmpty else { return [] }
        let saved = store.recordingReviews(project.id).read()
        return required.sorted { $0.key < $1.key }.compactMap { source in
            let revision = recordingRevision(source)
            guard !saved.permits(source, revision?.renderToken) else { return nil }
            let reason = revision == nil ? "Reopen the project or relink the original before reviewing." : saved.reason(for: source)
            return RecordingReview(source: source, title: project.mediaItem(source.media)?.name ?? source.name,
                                   reason: reason, project: project, saved: saved, opened: revision)
        }
    }

    @MainActor
    func confirmRecording(_ review: RecordingReview) throws {
        guard !isGone, !isDragging, ownsSavedSource(), rootProject == review.project,
              let revision = review.opened, recordingRevision(review.source) == revision else {
            throw ExportError.failed("The edit or recording changed. Reopen the project and check it again.")
        }
        try store.recordingReviews(rootProject.id).confirm(review.source, revision: revision, in: library.folder,
                                                           expected: review.saved)
    }

    /// First treatment on an open source or a manual Locate with its own
    /// confirmation. Never grant new permission for pre-existing edits.
    @MainActor
    func rememberRecordingChecks(previous: Project, audio: Set<UUID>, pictures: Set<UUID>) {
        guard ownsSavedSource() else { return }
        let project = rootProject
        let old = RecordingReviews.protectedSources(previous)
        let protected = RecordingReviews.protectedSources(project)
        var fresh = [RecordingReviews.Source: MediaFileIdentity]()
        for source in protected.subtracting(old) {
            let checked = source.treatment == .audio ? audio : pictures
            if checked.contains(source.media) { fresh[source] = recordingRevision(source) }
        }
        // A failed write leaves a missing approval. The edit itself is
        // preserved and the Export screen will request explicit review.
        try? store.recordingReviews(project.id).rememberNew(fresh, in: library.folder)
    }
}
