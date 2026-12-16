import AVFoundation
import EditorCore
import Foundation

// Remix (Core: MusicRemix.swift; docs/effects-and-keyframes.md, "Remix: music to length"): a music clip made a
// chosen length by cutting and rejoining the song where it sounds the same, so it ends naturally where the video
// ends. A target longer than the song extends it by playing sections again. The sound is read in the background
// (`analysisAudio`), the beats are the file's own (found first when it has none, and kept on it), and the remix
// goes in as one undo step. Progress and cancel: `audioAnalysis` (job `.remix`).

/// Where a remix ends, as the screens offer it.
enum MusicRemixEnd: String, CaseIterable, Identifiable {
    case videoEnd, playhead, marks

    var id: String { rawValue }
    var title: String {
        switch self {
        case .videoEnd: return "End of Video"
        case .playhead: return "Playhead"
        case .marks: return "In and Out Marks"
        }
    }
}

extension EditorModel {
    /// The clip a remix works on when none is named: the selected clip (a picture's linked sound) when it is music.
    var remixClip: Clip? {
        guard let id = selection else { return nil }
        let clip = soundClip(of: id) ?? project.clip(id)
        guard let clip, (try? project.musicRemixSource(of: clip.id)) != nil else { return nil }
        return clip
    }

    /// The Core target for an end the screens offer.
    func remixTarget(_ end: MusicRemixEnd) -> MusicRemixTarget {
        switch end {
        case .videoEnd: return .videoEnd
        case .playhead: return .endingAt(player.time)
        case .marks: return .marks
        }
    }

    /// Where the remix of a clip would go and how long it would be, for showing before it runs; nil when it can't.
    func remixRange(clipID: UUID? = nil, to end: MusicRemixEnd) -> TimeRange? {
        guard let id = clipID ?? remixClip?.id else { return nil }
        return try? project.musicRemixRange(of: id, target: remixTarget(end))
    }

    /// Remixes a music clip (the selected one when nil; or the pieces of an earlier remix of it) to end at
    /// `target`: shorter cuts sections out, longer plays sections again ("Remix music", one undo step). Runs in
    /// the background (`audioAnalysis` shows it; cancel there). Gives the plan used; nil, with `message`, when it
    /// couldn't be done or was cancelled.
    @MainActor
    @discardableResult
    func remixMusic(clipID: UUID? = nil, to target: MusicRemixTarget, reference: Int? = nil,
                    settings: MusicRemixSettings = MusicRemixSettings()) async -> MusicRemixPlan? {
        guard let id = clipID ?? remixClip?.id else {
            message = "Select a music clip on an audio track to remix."
            return nil
        }
        let request: RemixRequest
        do {
            request = try RemixRequest(project, clipID: id, target: target, reference: reference)
        } catch {
            message = EditorModel.describeRemix(error)
            return nil
        }
        let path = timelinePath, selected = selection, item = request.item
        guard request.protectsSpeech(in: rootProject) else {
            message = RemixRequest.Failure.protected.message
            return nil
        }
        let budget = Double(ProcessInfo.processInfo.physicalMemory) / 8
        guard item.duration.seconds * AnalysisSignal.standardRate * Double(MemoryLayout<Float>.stride) <= budget else {
            message = RemixRequest.Failure.memory.message
            return nil
        }
        guard let entry = library.entry(item.id), entry.matchesCensorTracks(of: item),
              let trackID = entry.audio(stream: request.stream)?.trackID else {
            message = RemixRequest.Failure.unavailable.message
            return nil
        }
        guard !Task.isCancelled, audioAnalysis.begin(.remix) else { return nil }
        defer { audioAnalysis.end() }
        let flag = audioAnalysis.flag
        let report = audioAnalysis.reporter()
        guard let signal = await analysisAudio.signal(for: item, stream: request.stream, mix: .music, cancel: flag,
                                                      progress: { report(0.4 * $0) }) else {
            if !flag.isCancelled, !Task.isCancelled, !isGone { message = RemixRequest.Failure.unavailable.message }
            return nil
        }
        let outcome: Result<(MusicRemixPlan, BeatGrid), Error> = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                Result(catching: {
                    try request.plan(signal, settings: settings, budget: budget, progress: report,
                                     cancelled: { flag.isCancelled })
                })
            }.value
        } onCancel: {
            flag.cancel()
        }
        guard !flag.isCancelled, !Task.isCancelled else { return nil }
        let plan: MusicRemixPlan, grid: BeatGrid
        switch outcome {
        case .success(let value): (plan, grid) = value
        case .failure(let error):
            if (error as? MusicRemixError) != .cancelled { message = EditorModel.describeRemix(error) }
            return nil
        }
        while isDragging {
            guard !flag.isCancelled, !Task.isCancelled, !isGone else { return nil }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let identity = await MediaFileIdentity.read(entry.asset.url)
        guard !flag.isCancelled, !Task.isCancelled, !isGone else { return nil }
        guard identity != nil, entry.fileIdentity == identity else {
            message = RemixRequest.Failure.unavailable.message
            return nil
        }
        guard !isDragging, timelinePath == path, selection == selected, request.isCurrent(project),
              request.protectsSpeech(in: rootProject), let current = library.entry(item.id),
              current.asset === entry.asset, current.audio(stream: request.stream)?.trackID == trackID,
              current.matchesCensorTracks(of: item) else {
            message = RemixRequest.Failure.changed.message
            return nil
        }
        var pieces: [UUID] = []
        var placement: (plan: MusicRemixPlan, shorterFade: Bool)?
        var failure: Error?
        let done = edit("Remix music") { p in
            do {
                if request.stream == 0, item.beats == nil { try p.setBeatGrid(grid, for: item.id) }
                pieces = try p.applyMusicRemix(plan, to: id, at: request.range.start, crossfade: settings.crossfade)
                placement = try request.finishPlacement(plan, pieces: pieces, in: &p, settings: settings)
            } catch {
                failure = error
                throw error
            }
        }
        guard done, let placement else {
            if let failure { message = EditorModel.describeRemix(failure) }
            return nil
        }
        if let first = pieces.first { selection = first }
        let placed = placement.plan
        let note = placement.shorterFade ? " Shortened crossfades to fit the recording." : ""
        let seconds = placed.duration.seconds.formatted(.number.precision(.fractionLength(2)))
        if !placed.withinTolerance {
            let asked = placed.target.seconds.formatted(.number.precision(.fractionLength(2)))
            message = "Remixed to \(seconds) s. You asked for \(asked) s. Undo restores the previous music." + note
        } else {
            let count = max(0, pieces.count - 1)
            message = "Remixed to \(seconds) s (\(count) \(count == 1 ? "join" : "joins"))." + note
        }
        return placed
    }

    /// The same, to an end the screens offer.
    @MainActor
    @discardableResult
    func remixMusic(clipID: UUID? = nil, to end: MusicRemixEnd,
                    settings: MusicRemixSettings = MusicRemixSettings()) async -> MusicRemixPlan? {
        await remixMusic(clipID: clipID, to: remixTarget(end), settings: settings)
    }

    static func describeRemix(_ error: Error) -> String {
        if let failure = error as? RemixRequest.Failure { return failure.message }
        switch error as? MusicRemixError {
        case .noBeat?: return "No steady beat was found in the music, so it can't be remixed."
        case .tooShort?: return "The song is too short for that length: its intro and ending alone are longer."
        case .tooLong?: return "That's too long to remix in one go."
        case .cancelled?: return "Remix cancelled."
        case .notMusic?: return "Remix works on a sound clip on an audio track, playing forwards at normal speed."
        case .linkedToPicture?: return "This sound belongs to a video: unlink it first to remix it."
        case .noRoom?: return "Other clips on the track are where the remix would go."
        case .noTarget?: return "Set where the music should end: the video, the playhead or in and out marks after it starts."
        case nil: return describe(error)
        }
    }
}
