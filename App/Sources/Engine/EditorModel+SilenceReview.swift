import EditorCore
import Foundation

/// A reviewed ripple edit remains tied to the exact sources, even when
/// relinking a recording leaves the project fields and URL unchanged.
struct SilenceReview {
    let ranges: [TimeRange]
    fileprivate let timeline: Project
    fileprivate let path: [UUID]
    fileprivate let sources: AudioScanSources
    fileprivate let flag: AnalysisCancelFlag
}

extension EditorModel {
    @MainActor
    func reviewSilences(settings: SilenceSettings, tracks: [UUID]?, within: TimeRange? = nil) async -> SilenceReview? {
        let state = audioAnalysis
        guard state.begin(.silence) else { return nil }
        defer { state.end() }
        let snapshot = project, path = timelinePath, flag = state.flag, library = self.library
        let scope = within ?? snapshot.markedRange
        func cancelled() -> Bool { flag.isCancelled || Task.isCancelled || isGone }
        do {
            let (input, sources) = try await Task.detached(priority: .userInitiated) {
                let sources = AudioScanSources(library)
                let input = try SilenceInput(snapshot, settings: settings, tracks: tracks, within: scope) { item in
                    guard let entry = library.entry(item.id) else { return 0 }
                    sources.include(item, source: entry)
                    return entry.streams.count
                }
                return (input, sources)
            }.value
            guard !cancelled() else { return nil }
            guard !input.routes.isEmpty else {
                message = "No audible clips in this range."
                return nil
            }
            guard await sources.isCurrent(all: false) else { throw EditError.noSound }
            let report = state.reporter()
            for (index, route) in input.routes.enumerated() {
                guard !cancelled() else { return nil }
                guard let item = snapshot.mediaItem(route.mediaID), let entry = library.entry(route.mediaID),
                      entry.streams.indices.contains(route.stream) else { throw EditError.noSound }
                sources.include(item, source: entry)
                guard let wave = await state.readWaveform(waveforms, item: item, source: entry, stream: route.stream)
                else { throw EditError.noSound }
                try await input.include(wave, for: route) { flag.isCancelled }
                report(Double(index + 1) / Double(input.routes.count + 1))
            }
            let pauses = try await input.pauses()
            guard await sources.isCurrent(all: true) else { throw EditError.noSound }
            guard !cancelled() else { return nil }
            guard timelinePath == path, project.matchesLoudnessScan(snapshot) else {
                message = "The timeline changed. Scan again."
                return nil
            }
            report(1)
            return SilenceReview(ranges: pauses, timeline: snapshot, path: path, sources: sources, flag: flag)
        } catch {
            if !cancelled() { message = "Some sound changed or could not be read. Check the recordings and scan again." }
            return nil
        }
    }

    @MainActor
    func applyReviewedSilences(_ review: SilenceReview, selected: Set<TimeRange>? = nil) async -> Bool {
        guard await canApplyAudioAnalysis(review.flag) else { return false }
        let current = await review.sources.isCurrent(all: true)
        guard !isGone, !Task.isCancelled, !review.flag.isCancelled else { return false }
        guard current, !isDragging, audioAnalysis.flag === review.flag, timelinePath == review.path,
              project.matchesLoudnessScan(review.timeline) else {
            message = "The timeline or recordings changed. Scan again."
            return false
        }
        return removeSilences(review.ranges.filter { selected?.contains($0) ?? true })
    }

    /// Apply only the reviewed match. Repeating the analysis here would permit a different result.
    @discardableResult
    func applyReviewedSync(_ match: AudioSyncResult, clip: UUID, reference: UUID, snapshot: Project) -> Bool {
        guard match.confidence >= AudioSyncResult.trustworthy, !isDragging, snapshot == project,
              !project.linkedClips(of: reference).contains(where: { $0.id == clip }) else { return false }
        return proEdit("Sync by sound") { _ = try $0.syncClips(to: reference, offsets: [clip: match.offset]) }
    }
}
