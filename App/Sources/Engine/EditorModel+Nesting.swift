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

    /// Turns clips (default: the selected clip, with its linked clips) into one compound clip, which is then
    /// selected. False when there is nothing to nest or a track is locked.
    @discardableResult
    func nestSelection(_ clipIDs: [UUID] = [], name: String? = nil) -> Bool {
        let ids = clipIDs.isEmpty ? selection.map { [$0] } ?? [] : clipIDs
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
            message = (failure as? NestError) == .notSimple
                ? "Set the compound clip back to normal speed first." : "Couldn't unnest this clip."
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
        let done = edit("Create multicam") { made = try $0.createMulticam(media: mediaIDs, sync: sync, name: name) }
        if !done { message = "Couldn't make a multicam sequence of these files." }
        return made
    }

    /// The same, lined up where the files' sounds match best (their waveforms are made first if needed).
    @MainActor
    @discardableResult
    func createMulticamSyncedBySound(_ mediaIDs: [UUID], name: String? = nil) async -> UUID? {
        var waves: [Waveform] = []
        for id in mediaIDs {
            guard let item = project.mediaItem(id), let wave = await soundShape(of: item) else {
                message = "A file has no sound to line it up by."
                return nil
            }
            waves.append(wave)
        }
        return createMulticam(mediaIDs, sync: .audio(waves), name: name)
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
        let when = time ?? player.time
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

    @MainActor
    private func soundShape(of item: MediaItem) async -> Waveform? {
        await withCheckedContinuation { (done: CheckedContinuation<Waveform?, Never>) in
            if let ready = waveforms.waveform(for: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
    }
}
