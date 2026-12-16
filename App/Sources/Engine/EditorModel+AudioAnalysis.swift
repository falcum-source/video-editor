import AVFoundation
import Combine
import EditorCore
import Foundation

// Beats, sync by sound and silence removal (Core: BeatDetection.swift, AudioSync.swift, SilenceRemoval.swift;
// docs/effects-and-keyframes.md, "Beats, sync by sound and silence removal"). The sound is read in the background
// (`analysisAudio`, at 11 025 Hz mono) or taken from the waveforms; every change is one undo step.

/// What an audio analysis is doing, for the screens: observe `model.audioAnalysis`. Used from the main thread.
final class AudioAnalysisProgress: ObservableObject {
    enum Job: String {
        case beats, sync, silence, remix

        var title: String {
            switch self {
            case .beats: return "Finding the beats"
            case .sync: return "Lining up by sound"
            case .silence: return "Finding silences"
            case .remix: return "Remixing the music"
            }
        }
    }

    /// What is running; nil when nothing is.
    @Published private(set) var job: Job? = nil
    /// 0…1 while it runs.
    @Published private(set) var fraction: Double = 0
    /// The last sync by sound: how sure each clip's match was (by clip id), for showing after it.
    @Published private(set) var lastSync: [UUID: AudioSyncResult] = [:]

    var isRunning: Bool { job != nil }
    private(set) var flag = AnalysisCancelFlag()
    private var run = 0

    /// Stops what is running; it then ends without changing anything.
    func cancel() { flag.cancel() }

    func begin(_ job: Job) -> Bool {
        guard self.job == nil else { return false }
        run += 1
        flag = AnalysisCancelFlag()
        fraction = 0
        self.job = job
        return true
    }

    /// A reporter for part `index` of `parts` (several files read one after the other), callable from any thread.
    @MainActor
    func reporter(part index: Int = 0, of parts: Int = 1) -> @Sendable (Double) -> Void {
        let run = self.run
        let n = Double(max(1, parts))
        return MediaReadProgress.reporter { [weak self] value in
            guard let self, self.job != nil, self.run == run else { return }
            let next = min(1, max(self.fraction, (Double(index) + min(max(value, 0), 1)) / n))
            if next != self.fraction { self.fraction = next }
        }
    }

    func setLastSync(_ results: [UUID: AudioSyncResult]) { lastSync = results }

    func end() {
        job = nil
        fraction = 0
    }
}

extension EditorModel {
    /// Wait outside an interactive undo group. Once a task is cancelled, sleep
    /// throws immediately. Retrying it would spin on the main actor until a
    /// finger-up event that the actor can no longer process.
    @MainActor
    func canApplyAudioAnalysis(_ flag: AnalysisCancelFlag) async -> Bool {
        while !isGone, !Task.isCancelled, !flag.isCancelled, audioAnalysis.flag === flag {
            if !isDragging { return true }
            do { try await Task.sleep(nanoseconds: 100_000_000) }
            catch { return false }
        }
        return false
    }

    // MARK: Beats

    /// The beats found in a media file, if detected.
    func beatGrid(of mediaID: UUID) -> BeatGrid? { project.mediaItem(mediaID)?.beats }

    /// Every beat heard on the timeline, for drawing (downbeats bigger) and the beat list.
    var timelineBeats: [TimelineBeat] { project.timelineBeats() }

    /// Finds the tempo, beats and downbeats of a media file and keeps them on it ("Detect beats", one undo step).
    /// Reads the file in the background (`audioAnalysis` shows it; cancel there). nil, with `message`, when no
    /// steady beat was found or it was cancelled.
    @MainActor
    @discardableResult
    func detectBeats(mediaID: UUID, settings: BeatSettings = BeatSettings()) async -> BeatGrid? {
        guard let item = project.mediaItem(mediaID), item.kind == .video || item.kind == .audio, item.hasAudio else {
            message = "That has no sound to find beats in."
            return nil
        }
        guard !Task.isCancelled, !isGone, audioAnalysis.begin(.beats) else { return nil }
        defer { audioAnalysis.end() }
        let flag = audioAnalysis.flag
        let report = audioAnalysis.reporter()
        let path = timelinePath
        guard let entry = library.entry(mediaID), entry.matchesCensorTracks(of: item) else {
            message = "Check the recording and its sound tracks before detecting beats."
            return nil
        }
        guard let signal = await analysisAudio.signal(for: item, mix: .music, cancel: flag, progress: { report(0.8 * $0) }) else {
            if !flag.isCancelled, !Task.isCancelled { message = "The sound of \(item.name) couldn't be read." }
            return nil
        }
        let found: BeatGrid? = await Task.detached(priority: .utility) { BeatDetector.analyze(signal, settings: settings) }.value
        guard !flag.isCancelled, !Task.isCancelled, !isGone else { return nil }
        guard let found, found.confidence >= 0.05 else {
            message = "No steady beat was found in \(item.name)."
            return nil
        }
        guard await canApplyAudioAnalysis(flag) else { return nil }
        // The beat grid is reused by Remix. A relink, including an in-place
        // replacement in Files, must not attach the previous song's timing.
        let identity = await MediaFileIdentity.read(entry.asset.url)
        guard !isGone, !flag.isCancelled, !Task.isCancelled else { return nil }
        guard !isDragging, path == timelinePath, project.mediaItem(mediaID) == item,
              identity != nil, identity == entry.fileIdentity,
              let current = library.entry(mediaID), current.asset === entry.asset,
              current.matchesCensorTracks(of: item) else {
            message = "The recording or timeline changed. Detect beats again."
            return nil
        }
        guard proEdit("Detect beats", { try $0.setBeatGrid(found, for: mediaID) }) else { return nil }
        return beatGrid(of: mediaID)
    }

    /// The same for a clip's media (the selected clip when nil; a picture's linked sound).
    @MainActor
    @discardableResult
    func detectBeats(clipID: UUID? = nil, settings: BeatSettings = BeatSettings()) async -> Bool {
        guard let id = clipID ?? selection, let clip = soundClip(of: id) ?? project.clip(id) else { return false }
        return await detectBeats(mediaID: clip.mediaID, settings: settings) != nil
    }

    /// Forgets a file's beats ("Clear beats").
    @discardableResult
    func clearBeats(mediaID: UUID) -> Bool {
        guard beatGrid(of: mediaID) != nil else { return false }
        return proEdit("Clear beats") { try $0.setBeatGrid(nil, for: mediaID) }
    }

    /// Snap points for a drag: the project's, the playhead, and the beats while `snapToBeats` is on. The
    /// timeline's drag code calls this instead of `project.snapPoints` to get beat snapping.
    func snapPoints(ignoring clipID: UUID?, extra: [Time] = []) -> [Time] {
        project.snapPoints(ignoring: clipID, extra: extra, beats: snapToBeats)
    }

    /// The beats as snap points (empty while `snapToBeats` is off), to add to a drag's own list.
    func beatSnapPoints(ignoring clipID: UUID? = nil) -> [Time] {
        snapToBeats ? project.beatSnapPoints(ignoring: clipID) : []
    }

    /// The music clip beats are taken from by default: the selected clip if its media has beats, else the clip
    /// with beats under the playhead, else the first clip with beats.
    var beatSourceClip: Clip? {
        let p = project
        func hasBeats(_ c: Clip) -> Bool { !(p.mediaItem(c.mediaID)?.beats?.beats.isEmpty ?? true) }
        if let c = selectedClip, hasBeats(c) { return c }
        let all = p.tracks.flatMap(\.clips).filter(hasBeats)
        return all.first { $0.range.contains(player.time) } ?? all.min { $0.start < $1.start }
    }

    /// Markers on a music clip's beats ("Add beat markers"): every `every`th beat, or only the bars' first beats.
    @discardableResult
    func addBeatMarkers(clipID: UUID? = nil, every: Int = 1, downbeatsOnly: Bool = false) -> Bool {
        guard let id = clipID ?? beatSourceClip?.id else {
            message = "Detect the beats of a music clip first."
            return false
        }
        var added = 0
        let done = proEdit("Add beat markers") {
            added = try $0.addBeatMarkers(clipID: id, every: every, downbeatsOnly: downbeatsOnly)
        }
        if done, added == 0 { message = "Every beat there already has a marker." }
        return done && added > 0
    }

    /// The clips "cut to the beat" works on when none are named: the selected clip and every clip after it on its
    /// track (not the music itself).
    func defaultBeatTargets() -> [UUID] {
        guard let clip = selectedClip,
              let track = project.tracks.first(where: { $0.clips.contains { $0.id == clip.id } }) else { return [] }
        let source = beatSourceClip
        return track.clips.filter { $0.start >= clip.start && $0.id != source?.id && ($0.linkID == nil || $0.linkID != source?.linkID) }
            .map(\.id)
    }

    /// Trims the clips (the selected one and the ones after it on its track by default) so each lasts `every`
    /// beats and every cut lands on a beat; what follows moves along ("Cut to the beat", one undo step).
    @discardableResult
    func cutToBeats(_ clipIDs: [UUID] = [], every: Int = 1, beatSource: UUID? = nil) -> Bool {
        let targets = clipIDs.isEmpty ? defaultBeatTargets() : clipIDs
        guard !targets.isEmpty else { return false }
        guard !project.timelineBeats(clipIDs: beatSource.map { [$0] }, excluding: Set(targets)).isEmpty else {
            message = "Detect the beats of a music clip on the timeline first."
            return false
        }
        var trimmed: [UUID] = []
        let done = proEdit("Cut to the beat") { trimmed = try $0.cutToBeats(targets, every: every, beatSource: beatSource) }
        if done, trimmed.isEmpty { message = "None of these clips reaches a beat." }
        return done && !trimmed.isEmpty
    }

    /// Cuts the clips (the selected one by default) on every `every`th beat ("Split at beats", one undo step).
    @discardableResult
    func splitAtBeats(_ clipIDs: [UUID] = [], every: Int = 1, beatSource: UUID? = nil) -> Bool {
        let targets = clipIDs.isEmpty ? (selection.map { [$0] } ?? []) : clipIDs
        guard !targets.isEmpty else { return false }
        return proEdit("Split at beats") { try $0.splitAtBeats(targets, every: every, beatSource: beatSource) }
    }

    // MARK: Sync by sound

    /// The clip a clip is lined up with when none is named: the clip with sound (on another track, not linked to
    /// it) that plays longest beside it, else the one with sound under the playhead.
    func defaultSyncReference(for clipID: UUID) -> Clip? {
        guard let clip = project.clip(clipID) else { return nil }
        let own = Set(project.linkedClips(of: clipID).map(\.id))
        let candidates = project.tracks.flatMap(\.clips).filter { !own.contains($0.id) && project.hasSound($0) }
        func overlap(_ c: Clip) -> Time { max(.zero, min(c.end, clip.end) - max(c.start, clip.start)) }
        if let best = candidates.max(by: { overlap($0) < overlap($1) }), overlap(best) > .zero { return best }
        return candidates.first { $0.range.contains(player.time) }
    }

    /// Where each clip's file sits against the reference clip's file, found from their sound (read in the
    /// background). Clips with no sound, or that couldn't be read, are left out. `maxLag`: the furthest apart they
    /// can be (nil: anywhere).
    @MainActor
    func findSync(reference: UUID, clips: [UUID], maxLag: Time? = nil) async -> [UUID: AudioSyncResult] {
        guard let refClip = soundClip(of: reference), let refItem = project.mediaItem(refClip.mediaID) else { return [:] }
        guard audioAnalysis.begin(.sync) else { return [:] }
        defer { audioAnalysis.end() }
        let flag = audioAnalysis.flag
        // Each clip's own stream of its file (a game recording's microphone clip syncs by the microphone).
        let others = clips.compactMap { id -> (UUID, MediaItem, Int)? in
            guard id != reference, let c = soundClip(of: id), let item = project.mediaItem(c.mediaID) else { return nil }
            return (id, item, c.audioStreamIndex)
        }
        let parts = others.count + 1
        guard let refSignal = await analysisAudio.signal(for: refItem, stream: refClip.audioStreamIndex, cancel: flag,
                                                         progress: audioAnalysis.reporter(part: 0, of: parts)) else {
            if !flag.isCancelled, !Task.isCancelled { message = "The sound of \(refItem.name) couldn't be read." }
            return [:]
        }
        var out: [UUID: AudioSyncResult] = [:]
        for (i, (id, item, stream)) in others.enumerated() {
            guard !flag.isCancelled,
                  let signal = await analysisAudio.signal(for: item, stream: stream, cancel: flag,
                                                          progress: audioAnalysis.reporter(part: i + 1, of: parts)) else { continue }
            let result = await Task.detached(priority: .utility) {
                AudioSync.offset(of: signal, against: refSignal, maxLag: maxLag)
            }.value
            if let result { out[id] = result }
        }
        if flag.isCancelled || Task.isCancelled || isGone { return [:] }
        audioAnalysis.setLastSync(out)
        return out
    }

    /// Moves the clips (the selected one by default; each with its linked clips) so their sound lines up with the
    /// reference clip's (by default the one playing beside it): "Sync by sound", one undo step. Matches less sure
    /// than `minimumConfidence` aren't applied (`message` says so; `audioAnalysis.lastSync` has the details).
    @MainActor
    @discardableResult
    func syncBySound(reference: UUID? = nil, clips: [UUID] = [], minimumConfidence: Double = AudioSyncResult.trustworthy,
                     maxLag: Time? = nil) async -> Bool {
        let targets = clips.isEmpty ? (selection.map { [$0] } ?? []) : clips
        guard let first = targets.first, let ref = reference ?? defaultSyncReference(for: first)?.id else {
            message = "Choose a clip to line it up with."
            return false
        }
        let before = project, path = timelinePath
        let found = await findSync(reference: ref, clips: targets, maxLag: maxLag)
        let flag = audioAnalysis.flag
        guard !flag.isCancelled, !Task.isCancelled, !isGone else { return false }
        let sure = found.filter { $0.value.confidence >= minimumConfidence }
        guard !sure.isEmpty else {
            if !found.isEmpty { message = "The sounds didn't match clearly enough to line them up." }
            else if message == nil { message = "There was no sound to line up." }
            return false
        }
        // Offsets are between the files whose sound was read: the clips' sound clips, which share their timing.
        guard await canApplyAudioAnalysis(flag) else { return false }
        guard timelinePath == path, project == before else {
            message = "The timeline changed. Analyze the sound again."
            return false
        }
        let done = proEdit("Sync by sound") { try $0.syncClips(to: ref, offsets: sure.mapValues(\.offset)) }
        if done, sure.count < found.count {
            message = "\(found.count - sure.count) of the clips didn't match clearly enough and stayed where they were."
        }
        return done
    }

    // MARK: Silence

    /// The silences on the timeline (between the in and out marks when set), to show as a preview list and on the
    /// timeline. `tracks`: the tracks whose sound counts (nil: every one heard). Waits for the waveforms.
    @MainActor
    func silencePreview(settings: SilenceSettings = SilenceSettings(), tracks: [UUID]? = nil,
                        within: TimeRange? = nil) async -> [TimeRange] {
        guard audioAnalysis.begin(.silence) else { return [] }
        defer { audioAnalysis.end() }
        let flag = audioAnalysis.flag
        let clips = project.tracks.filter { tracks?.contains($0.id) ?? true }.flatMap(\.clips)
            .filter { project.mediaItem($0.mediaID)?.hasAudio == true }
        let report = audioAnalysis.reporter()
        // Each file's streams as its clips there play them (a clip per stream: those streams drawn as one).
        let waves = await streamWaveforms(for: clips)
        guard !flag.isCancelled else { return [] }
        report(1)
        return project.findSilences(waveforms: waves, settings: settings, tracks: tracks, within: within ?? markedRange)
    }

    /// Cuts the silences out and closes the gaps on every unlocked track (or only `tracks`) and the tracks linked
    /// to them: "Remove silences", one undo step. Use a preview right away: after another edit its times are stale.
    @discardableResult
    func removeSilences(_ ranges: [TimeRange], tracks: [UUID]? = nil) -> Bool {
        guard !ranges.isEmpty else { return false }
        let playhead = player.time
        var removed: [TimeRange] = []
        let done = proEdit("Remove silences") { removed = try $0.removeSilences(ranges, tracks: tracks) }
        if done { player.seek(to: Project.timeAfterCuts(playhead, removed)) }
        return done
    }

    /// Finds and removes the silences in one go (one undo step). False, with `message`, when there were none.
    @MainActor
    @discardableResult
    func removeSilences(settings: SilenceSettings = SilenceSettings(), tracks: [UUID]? = nil) async -> Bool {
        let before = project, path = timelinePath
        let found = await silencePreview(settings: settings, tracks: tracks)
        let flag = audioAnalysis.flag
        guard !flag.isCancelled, !Task.isCancelled, !isGone else { return false }
        guard !found.isEmpty else {
            message = "No silences that long were found."
            return false
        }
        guard await canApplyAudioAnalysis(flag) else { return false }
        guard timelinePath == path, project == before else {
            message = "The timeline changed. Analyze the sound again."
            return false
        }
        return removeSilences(found)
    }

    /// Stops a beat, sync or silence analysis going on.
    func cancelAudioAnalysis() { audioAnalysis.cancel() }
}
