import EditorCore
import Foundation

// Adjustment layers, nested sequences (compound clips) and multicam for the screens. Every call is one undo step.
// The rules are in EditorCore (Adjustment.swift, Nesting.swift, Multicam.swift).
extension EditorModel {
    // MARK: Adjustment layers

    /// A new adjustment layer at the playhead, five seconds long, on the highest unlocked video track above the
    /// lowest one (a video track is added for it when there is none), selected. False if it couldn't be placed.
    @discardableResult
    func addAdjustmentLayer() -> Bool {
        let time = player.time
        var made: UUID?
        let done = edit("Add adjustment layer") { project in
            var track = project.videoTracks.dropFirst().last(where: { !$0.locked })?.id
            if track == nil { track = project.addTrack(.video) }
            guard let track else { throw EditError.trackLocked }
            made = try project.insertAdjustmentLayer(at: time, track: track).id
        }
        if done, let made { selection = made }
        if !done { message = "Couldn't add an adjustment layer here." }
        return done
    }

    /// Whether a clip is an adjustment layer (drawn on the timeline as a plain coloured bar with its name).
    func isAdjustmentLayer(_ clipID: UUID) -> Bool { project.clip(clipID).map(project.isAdjustmentLayer) ?? false }

    // MARK: Nesting

    /// Copy the sequence in the bin without switching timelines. A multicam copy
    /// is an ordinary sequence whose tracks can be edited independently.
    @discardableResult
    func duplicateSequence(_ id: UUID) -> UUID? {
        guard timelinePath.isEmpty, !isDragging else { return nil }
        var copy: UUID?
        guard edit("Duplicate sequence", { copy = try $0.duplicateSequence(id) }) else {
            message = "Couldn’t duplicate this sequence."
            return nil
        }
        return copy
    }

    /// Turns clips (default: the selected clips, with their linked and grouped clips) into one compound clip, which is then
    /// selected. False when there is nothing to nest or a track is locked.
    @discardableResult
    func nestSelection(_ clipIDs: [UUID] = [], name: String? = nil) -> Bool {
        let ids = clipIDs.isEmpty ? selectedIDs : clipIDs
        guard !ids.isEmpty else { return false }
        var made: UUID?
        snapshotBefore("Nest")
        let done = edit("Nest") { made = try $0.nest(clipIDs: ids, name: name) }
        if done, let made { selection = made }
        if !done { message = "Couldn't nest these clips: is a track locked?" }
        return done
    }

    /// Puts the selected compound clip's content back on the timeline; the first clip put back is selected.
    @discardableResult
    func unnest() -> Bool {
        guard let id = selection else { return false }
        var placed: [UUID] = []
        var failure: Error?
        let done = edit("Unnest") { p in
            do { placed = try p.unnest(id) } catch { failure = error; throw error }
        }
        if done { selection = placed.first }
        if !done {
            if failure is NestedMixConflict {
                message = "Unnest would change the sound. Open the sequence to edit its clips while keeping both mixer settings."
            } else {
                message = (failure as? NestError) == .notSimple
                    ? "Set the compound clip back to normal speed first." : "Couldn't unnest this clip."
            }
        }
        return done
    }

    /// Whether a clip is a compound clip (its media is a nested sequence; a multicam clip is one too).
    func isCompoundClip(_ clipID: UUID) -> Bool { project.clip(clipID).map(project.isCompoundClip) ?? false }

    /// The names of the timelines from the main one to the open one, for a path bar ("Main › Nested sequence 1").
    var timelineNames: [String] {
        ["Main"] + timelinePath.map { id in rootProject.nestedSequence(id)?.name ?? "Sequence" }
    }

    /// Edits a nested sequence on its own timeline (as double-clicking a nested sequence in Premiere): from now on
    /// `project` is that sequence, the player plays it, and every edit changes it. Give a nested sequence's id, or
    /// a compound clip's on the timeline being edited. False when there is no such sequence or a drag is going on.
    @discardableResult
    func openSequence(_ id: UUID) -> Bool {
        guard !isDragging else { return false }
        let sequence = project.clip(id)?.mediaID ?? id
        guard rootProject.nestedSequence(sequence) != nil else { return false }
        if let at = timelinePath.firstIndex(of: sequence) {
            // Already open further out: back to it.
            timelinePath.removeSubrange((at + 1)...)
            timelineTimes.removeSubrange(min(at + 1, timelineTimes.count)...)
        } else {
            timelineTimes.append(player.time)
            timelinePath.append(sequence)
        }
        selection = nil
        projectChanged()
        player.seek(to: .zero)
        return true
    }

    /// Back to the timeline the open nested sequence was opened from, the playhead where it was there.
    @discardableResult
    func closeSequence() -> Bool {
        guard !timelinePath.isEmpty, !isDragging else { return false }
        timelinePath.removeLast()
        let time = timelineTimes.popLast() ?? .zero
        selection = nil
        projectChanged()
        player.seek(to: time)
        return true
    }

    // MARK: Multicam

    /// Lines up media files as the angles of a new multicam sequence, which then is in the media list to be placed
    /// like any (`place`). `sync`: by start timecode, by a sync point in each file, or `.start`. For lining them
    /// up by their sound, use `createMulticamSyncedBySound`. Gives the sequence's id (its media item's id).
    @discardableResult
    func createMulticam(_ mediaIDs: [UUID], sync: MulticamSync = .start, name: String? = nil) -> UUID? {
        var made: UUID?
        let done = edit("Create multicam") { project in
            let id = try project.createMulticam(media: mediaIDs, sync: sync, name: name)
            // A silent camera may be selected before the external recorder.
            if let first = project.nestedSequence(id)?.multicam?.angles.firstIndex(where: { $0.audioTrackID != nil }),
               first > 0 {
                try project.setMulticamAudio(id, angle: first, followsVideo: false)
            }
            made = id
        }
        if !done { message = "Couldn't make a multicam sequence of these files." }
        return made
    }

    /// The same, lined up where the files' sounds match best: read at the analysis rate and cross-correlated
    /// (AudioSync.swift; `audioAnalysis` shows the progress, `audioAnalysis.lastSync` how sure each match is, by
    /// media id). When a file's sound can't be read that way, from the waveforms instead.
    @MainActor
    @discardableResult
    func createMulticamSyncedBySound(_ mediaIDs: [UUID], name: String? = nil) async -> UUID? {
        guard mediaIDs.count > 1, audioAnalysis.begin(.sync) else { return nil }
        defer { audioAnalysis.end() }
        let flag = audioAnalysis.flag
        if let offsets = await soundOffsets(mediaIDs) {
            guard !isGone, !flag.isCancelled else { return nil }
            let made = createMulticam(mediaIDs, sync: .offsets(offsets), name: name)
            if made != nil, audioAnalysis.lastSync.values.contains(where: { $0.confidence < AudioSyncResult.trustworthy }) {
                message = "Some angles didn't match clearly by sound: check how they line up."
            }
            return made
        }
        var waves: [Waveform] = []
        for id in mediaIDs {
            guard !isGone, !flag.isCancelled else { return nil }
            guard let item = project.mediaItem(id), let wave = await soundShape(of: item) else {
                guard !flag.isCancelled else { return nil }
                message = "A file has no sound to line it up by."
                return nil
            }
            waves.append(wave)
        }
        let shapes = waves
        let offsets = await Task.detached(priority: .userInitiated) {
            MulticamSyncMath.starts(audio: shapes)
        }.value
        guard !isGone, !flag.isCancelled else { return nil }
        return createMulticam(mediaIDs, sync: .offsets(offsets), name: name)
    }

    /// Keep the take under the playhead, even when existing clips fill the current track.
    /// The normal nearest-free placement would put it after those clips, outside the switcher.
    @discardableResult
    func placeMulticamAtPlayhead(_ id: UUID) -> Bool {
        let start = project.settings.frameRate.floor(player.time)
        var inserted: UUID?
        let done = edit("Place multicam") { project in
            guard let item = project.mediaItem(id), project.nestedSequence(id)?.multicam != nil else {
                throw EditError.noSuchMedia
            }
            let span = TimeRange(start: start, duration: item.duration)
            let trackID: UUID
            if let top = project.videoTracks.last, !top.locked, !top.hidden,
               !top.clips.contains(where: { $0.range.overlaps(span) }) {
                trackID = top.id
            } else {
                trackID = project.addTrack(.video)
            }
            inserted = try project.insert(media: id, inTrack: trackID, at: start).id
        }
        if done, let inserted { selection = inserted }
        if !done { message = "The multicam sequence was created but couldn’t be placed here." }
        return done
    }

    /// The multicam clip that switching angles works on: the selected clip if it is multicam and under the
    /// playhead, else the multicam clip under the playhead on the highest video track.
    var multicamClipAtPlayhead: Clip? {
        let time = player.time, p = project
        func isMulticam(_ clip: Clip) -> Bool { p.nestedSequence(clip.mediaID)?.multicam != nil }
        if let clip = selectedClip, isMulticam(clip), clip.range.contains(time) { return clip }
        return p.videoTracks.reversed().lazy.compactMap { $0.clip(at: time) }.first(where: isMulticam)
    }

    /// The angles' names of a multicam clip (empty for any other clip), for the angle buttons.
    func multicamAngles(of clipID: UUID) -> [String] {
        guard let clip = project.clip(clipID), let info = project.nestedSequence(clip.mediaID)?.multicam else { return [] }
        return info.angles.map(\.name)
    }

    /// Cuts to another angle at the playhead (also while playing, as in Premiere's multicam view), on
    /// `multicamClipAtPlayhead`. The angle shown from there on is selected.
    @discardableResult
    func switchAngle(_ angle: Int, at time: Time? = nil) -> Bool {
        guard let clip = multicamClipAtPlayhead else { return false }
        // A live tap in the last half-frame can round to the next clip. Never rewrite the full take there.
        let when = time ?? player.time
        guard project.settings.frameRate.snap(when) < clip.end else { return false }
        var shown: UUID?
        let done = edit("Switch angle") { shown = try $0.switchAngle(clip.id, to: angle, at: when) }
        if done, let shown { selection = shown }
        return done
    }

    /// Which angle's sound a multicam clip's sequence plays, or that it follows the angle shown.
    @discardableResult
    func setMulticamAudio(of clipID: UUID, angle: Int, followsVideo: Bool) -> Bool {
        guard let clip = project.clip(clipID) else { return false }
        return edit("Multicam sound") { try $0.setMulticamAudio(clip.mediaID, angle: angle, followsVideo: followsVideo) }
    }

    /// Where each file starts in the first file's time, from their sound; nil when one couldn't be read (or the
    /// reading was cancelled, or another analysis is running).
    @MainActor
    private func soundOffsets(_ mediaIDs: [UUID]) async -> [Time]? {
        let items = mediaIDs.compactMap { project.mediaItem($0) }
        guard items.count == mediaIDs.count, items.count > 1 else { return nil }
        let flag = audioAnalysis.flag
        var signals: [AnalysisSignal] = []
        for (i, item) in items.enumerated() {
            guard let signal = await analysisAudio.signal(for: item, cancel: flag,
                                                          progress: audioAnalysis.reporter(part: i, of: items.count)) else { return nil }
            signals.append(signal)
        }
        let read = signals
        let results = await Task.detached(priority: .utility) { AudioSync.offsets(read) }.value
        guard !flag.isCancelled, results.allSatisfy({ $0 != nil }) else { return nil }
        var sure: [UUID: AudioSyncResult] = [:]
        for (id, r) in zip(mediaIDs, results) { sure[id] = r }
        audioAnalysis.setLastSync(sure)
        return results.map { $0!.offset }
    }

    @MainActor
    private func soundShape(of item: MediaItem) async -> Waveform? {
        await withCheckedContinuation { (done: CheckedContinuation<Waveform?, Never>) in
            if let ready = waveforms.waveform(for: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
    }
}
