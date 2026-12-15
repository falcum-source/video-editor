import EditorCore
import Foundation

extension EditorModel {
    /// A preview for an explicit ripple edit. Missing audio must not be interpreted as a pause, and
    /// computing levels for long recordings should not interrupt the editor's main thread.
    @MainActor
    func reviewSilences(settings: SilenceSettings, track: UUID?) async -> [TimeRange]? {
        let state = audioAnalysis
        guard state.begin(.silence) else { return nil }
        defer { state.end() }
        let snapshot = project
        let scope = snapshot.markedRange ?? TimeRange(start: .zero, end: snapshot.duration)
        let clips = snapshot.tracks.filter { snapshot.isAudible($0) && (track == nil || $0.id == track) }
            .flatMap(\.clips).filter { !$0.muted && snapshot.playsOwnSound($0) && $0.range.overlaps(scope) }
        guard !clips.isEmpty else {
            message = "No audible clips in this range."
            return nil
        }
        let waves = await streamWaveforms(for: clips)
        guard !state.flag.isCancelled, !Task.isCancelled else { return nil }
        guard clips.allSatisfy({ waves[$0.mediaID]?.isEmpty == false }) else {
            message = "Some sound could not be read. Check for offline files."
            return nil
        }
        state.reporter()(0.6)
        let ranges = await Task.detached(priority: .userInitiated) {
            snapshot.findSilences(waveforms: waves, settings: settings, tracks: track.map { [$0] }, within: scope)
        }.value
        guard !state.flag.isCancelled, !Task.isCancelled else { return nil }
        guard snapshot == project else {
            message = "The timeline changed. Scan again."
            return nil
        }
        return ranges
    }

    /// Apply only the reviewed match. Repeating the analysis here would permit a different result.
    @discardableResult
    func applyReviewedSync(_ match: AudioSyncResult, clip: UUID, reference: UUID, snapshot: Project) -> Bool {
        guard match.confidence >= AudioSyncResult.trustworthy, !isDragging, snapshot == project,
              !project.linkedClips(of: reference).contains(where: { $0.id == clip }) else { return false }
        return proEdit("Sync by sound") { _ = try $0.syncClips(to: reference, offsets: [clip: match.offset]) }
    }
}
