import AVFoundation
import EditorCore
import Foundation

struct RecordingReviewScope: Hashable, Sendable {
    var range: ExportRange = .whole
    var video = true
    var audio = true
    var openSequence = false
}

struct RecordingReview: Identifiable, Sendable {
    let scope: RecordingReviewScope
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
    private func recordingRevision(_ source: RecordingReviews.Source, item: MediaItem? = nil) -> MediaFileIdentity? {
        guard let item = item ?? rootProject.mediaItem(source.media), item.fileName == source.name,
              let loaded = library.entry(item.id), loaded.canPlay(item),
              loaded.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
              source.treatment != .audio || loaded.matchesCensorTracks(of: item),
              source.treatment != .picture || loaded.video != nil else { return nil }
        return loaded.fileIdentity
    }

    @MainActor
    func pendingRecordingReviews(_ scope: RecordingReviewScope = .init()) async -> [RecordingReview] {
        let project = rootProject
        let timeline = scope.openSequence ? self.project : project
        let folder = library.folder
        let reviews = store.recordingReviews(project.id)
        // Only value snapshots cross the actor boundary. Keep AVFoundation
        // tracks and assets in the editor, including when a scene deactivates.
        let worker = Task.detached(priority: .userInitiated) { () -> [(RecordingReviews.Source, MediaItem, MediaFileIdentity?, RecordingReviews.Snapshot)] in
            guard !Task.isCancelled, let range = scope.range.resolve(in: timeline) else { return [] }
            let required = RecordingReviews.required(timeline, range: range, video: scope.video, audio: scope.audio)
            guard !Task.isCancelled, !required.isEmpty else { return [] }
            let saved = reviews.read()
            let media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return required.sorted { $0.key < $1.key }.compactMap { source in
                guard !Task.isCancelled, let item = media[source.media] else { return nil }
                let token = source.current(in: folder)
                return (source, item, token, saved)
            }
        }
        let rows = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, !isGone, project == rootProject else { return [] }
        return rows.compactMap { source, item, current, saved in
            if library.entry(source.media)?.fileIdentity == current,
               saved.permits(source, current?.renderToken) { return nil }
            let revision = recordingRevision(source, item: item) == current ? current : nil
            let reason = revision == nil ? "Reopen the project or relink the original before reviewing." : saved.reason(for: source)
            return RecordingReview(scope: scope, source: source, title: item.name, reason: reason,
                                   project: project, saved: saved, opened: revision)
        }
    }

    @MainActor
    func confirmRecording(_ review: RecordingReview) async throws {
        let changed = ExportError.failed("The edit or recording changed. Reopen the project and check it again.")
        guard let revision = review.opened else { throw changed }
        let reviews = store.recordingReviews(review.project.id)
        let folder = library.folder
        let worker = Task.detached(priority: .userInitiated) {
            try reviews.prepare(review.source, revision: revision, in: folder, expected: review.saved)
        }
        let staged = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard !isGone, !isDragging, ownsSavedSource(), rootProject == review.project,
              recordingRevision(review.source) == revision else { throw changed }
        try staged.publish()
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
