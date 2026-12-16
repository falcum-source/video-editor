import EditorCore
import Foundation

// Pro editing for the screens: trim tools (roll, slip, slide, ripple trims), in/out marks with lift, extract and
// three-point edits, and the J/K/L shuttle. The rules are in Core (TrimTools.swift, Marks.swift, Shuttle.swift);
// docs/effects-and-keyframes.md, "Trim tools, marks and shuttle". Each edit is one undo step; inside
// `beginDrag()`/`endDrag(name)` the calls of a drag become one. They return false (and change nothing) when the edit
// can't be done; outside a drag `message` then says why.
extension EditorModel {
    // MARK: Trim tools

    /// Moves the cut between a clip and the clip touching it on the right to a time ("Roll edit").
    @discardableResult
    func rollEdit(_ leftClipID: UUID, to time: Time) -> Bool {
        proEdit("Roll edit") { _ = try $0.roll(leftClipID, to: time) }
    }

    /// Plays another part of the clip's media in the same place: the media moves by `offset` of timeline time
    /// (positive: a later part) ("Slip").
    @discardableResult
    func slip(_ clipID: UUID, by offset: Time) -> Bool {
        proEdit("Slip") { _ = try $0.slip(clipID, by: offset) }
    }

    /// Slips a clip so it starts at this time of its media. For a drag: pass the media time under the finger.
    @discardableResult
    func slip(_ clipID: UUID, toSourceStart sourceStart: Time) -> Bool {
        proEdit("Slip") { _ = try $0.slip(clipID, toSourceStart: sourceStart) }
    }

    /// Moves a clip between its neighbours, which are trimmed to keep touching it ("Slide").
    @discardableResult
    func slide(_ clipID: UUID, by offset: Time) -> Bool {
        proEdit("Slide") { _ = try $0.slide(clipID, by: offset) }
    }

    /// Slides a clip so it starts at this time. For a drag: pass where the finger puts its start.
    @discardableResult
    func slide(_ clipID: UUID, toStart start: Time) -> Bool {
        proEdit("Slide") { _ = try $0.slide(clipID, toStart: start) }
    }

    /// Drags a clip's left edge with a ripple: the clip stays where it starts, what follows moves ("Ripple trim").
    @discardableResult
    func rippleTrimStart(_ clipID: UUID, to time: Time) -> Bool {
        proEdit("Ripple trim") { _ = try $0.rippleTrimStart(clipID, to: time) }
    }

    /// Drags a clip's right edge with a ripple: what follows moves along ("Ripple trim").
    @discardableResult
    func rippleTrimEnd(_ clipID: UUID, to time: Time) -> Bool {
        proEdit("Ripple trim") { _ = try $0.rippleTrimEnd(clipID, to: time) }
    }

    // MARK: Timeline marks

    var inPoint: Time? { project.inPoint }
    var outPoint: Time? { project.outPoint }
    /// In to out (from the start or to the end where one is missing); nil without marks. Export it with
    /// `ExportSettings.range = .range(model.markedRange!)`.
    var markedRange: TimeRange? { project.markedRange }

    /// Marks in at the playhead ("Mark in").
    func markIn() { edit("Mark in") { $0.setInPoint(self.player.time) } }

    /// Marks out at the playhead, the frame under it included ("Mark out").
    func markOut() {
        let rate = project.settings.frameRate
        let end = rate.floor(player.time) + rate.frame
        edit("Mark out") { $0.setOutPoint(end) }
    }

    func setInPoint(_ time: Time?) { edit("Mark in") { $0.setInPoint(time) } }
    /// `time`: where the marked part ends (the first frame not in it).
    func setOutPoint(_ time: Time?) { edit("Mark out") { $0.setOutPoint(time) } }
    func clearInOut() { edit("Clear in and out") { $0.clearInOut() } }

    /// Marks in and out around the selected clip ("Mark clip").
    func markSelectedClip() {
        guard let id = selection else { return }
        edit("Mark clip") { try $0.markClip(id) }
    }

    func goToInPoint() { if let t = project.inPoint { player.seek(to: t) } }
    func goToOutPoint() { if let t = project.outPoint { player.seek(to: t) } }

    /// Removes in to out from the tracks (every unlocked one when nil), leaving a gap ("Lift").
    @discardableResult
    func lift(tracks: [UUID]? = nil) -> Bool { proEdit("Lift") { _ = try $0.lift(tracks: tracks) } }

    /// Removes in to out and closes the gap ("Extract"). The playhead goes to the in mark.
    @discardableResult
    func extract(tracks: [UUID]? = nil) -> Bool {
        var start: Time?
        let done = proEdit("Extract") { start = try $0.extract(tracks: tracks).start }
        if done, let start { player.seek(to: start) }
        return done
    }

    // MARK: Source marks and three-point edits

    func sourceMarks(of mediaID: UUID) -> SourceMarks? { project.sourceMarks(of: mediaID) }
    /// The marked part of a video or sound file (all of it where unmarked), in the file's time.
    func sourceRange(of mediaID: UUID) -> TimeRange? { project.sourceRange(of: mediaID) }

    /// Marks in at a time of a media file (the source viewer's playhead) ("Mark source in").
    func markSourceIn(_ mediaID: UUID, at time: Time?) {
        proEdit("Mark source in") { try $0.setSourceIn(mediaID, time) }
    }

    /// Marks out at a time of a media file, the frame there included ("Mark source out"). nil clears it.
    func markSourceOut(_ mediaID: UUID, at time: Time?) {
        let rate = project.settings.frameRate
        proEdit("Mark source out") { try $0.setSourceOut(mediaID, time.map { rate.floor($0) + rate.frame }) }
    }

    func clearSourceMarks(_ mediaID: UUID) { edit("Clear source marks") { $0.clearSourceMarks(mediaID) } }

    /// The tracks a three-point edit uses unless the screen picks others: the lowest unlocked video track for a
    /// picture, the first unlocked audio track for sound (nil where the media has none of that, or all are locked).
    func defaultSourceTargets(for mediaID: UUID) -> (video: UUID?, audio: UUID?) {
        guard let item = project.mediaItem(mediaID) else { return (nil, nil) }
        let video = Project.fits(item, on: .video) ? project.videoTracks.first { !$0.locked }?.id : nil
        let audio = Project.fits(item, on: .audio) ? project.audioTracks.first { !$0.locked }?.id : nil
        return (video, audio)
    }

    /// Inserts the marked part of a media file at the timeline's in mark, else ending at its out mark, else at the
    /// playhead; what follows moves later ("Insert"). The new clip is selected and the playhead goes to its end.
    @discardableResult
    func insertSource(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?) -> Bool {
        sourceEdit("Insert", mediaID, .insert, videoTrack, audioTrack, fitToFill: false)
    }

    /// The same, replacing what it covers ("Overwrite").
    @discardableResult
    func overwriteSource(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?) -> Bool {
        sourceEdit("Overwrite", mediaID, .overwrite, videoTrack, audioTrack, fitToFill: false)
    }

    /// The marked part fills the timeline's in to out exactly, its speed changed to fit ("Fit to fill").
    @discardableResult
    func fitToFill(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?, mode: SourceEditMode = .overwrite) -> Bool {
        sourceEdit("Fit to fill", mediaID, mode, videoTrack, audioTrack, fitToFill: true)
    }

    /// With the default tracks (`defaultSourceTargets`).
    @discardableResult
    func insertSource(_ mediaID: UUID) -> Bool {
        let targets = defaultSourceTargets(for: mediaID)
        return insertSource(mediaID, videoTrack: targets.video, audioTrack: targets.audio)
    }

    @discardableResult
    func overwriteSource(_ mediaID: UUID) -> Bool {
        let targets = defaultSourceTargets(for: mediaID)
        return overwriteSource(mediaID, videoTrack: targets.video, audioTrack: targets.audio)
    }

    private func sourceEdit(_ name: String, _ mediaID: UUID, _ mode: SourceEditMode, _ video: UUID?, _ audio: UUID?,
                            fitToFill: Bool) -> Bool {
        let playhead = player.time
        var placed: [Clip] = []
        let done = proEdit(name) { p in
            if let item = p.mediaItem(mediaID) { p.matchFirstVideo(item) }
            placed = try p.sourceEdit(media: mediaID, mode: mode, at: playhead, videoTrack: video, audioTrack: audio,
                                      fitToFill: fitToFill)
        }
        if done, let first = placed.first {
            selection = first.id
            player.seek(to: first.end)
        }
        return done
    }

    // MARK: Shuttle and moving the playhead

    /// J (`.backward`), K (`.stop`), L (`.forward`): repeated presses play 1×, 2×, 4×, 8×; the other way's key turns
    /// round at 1×.
    func shuttle(_ key: ShuttleKey) { player.shuttle(key) }

    /// The speed it plays at now: 0 stopped, negative backward. Observe `model.player`.
    var shuttleRate: Double { player.currentShuttleRate }

    /// Stops and moves the playhead by whole frames (negative: back).
    func stepFrame(_ frames: Int) {
        player.pause()
        player.step(by: frames, frameRate: project.settings.frameRate)
    }

    /// Moves the playhead to the next or previous place where a clip starts or ends, on any track.
    func jumpToEdit(_ direction: EditDirection) {
        if let time = project.editPoint(direction, from: player.time) { player.seek(to: time) }
    }

    // MARK: Helpers

    /// `edit`, and outside a drag a message saying why it couldn't be done.
    @discardableResult
    func proEdit(_ name: String, _ change: (inout Project) throws -> Void) -> Bool {
        var failure: Error?
        let done = edit(name) { p in
            do { try change(&p) } catch { failure = error; throw error }
        }
        if !done, !isDragging, let failure { message = EditorModel.describe(failure) }
        return done
    }

    static func describe(_ error: Error) -> String {
        switch error as? EditError {
        case .noRoom?: return "There's no more room that way: the media or a clip next to it stops it."
        case .noEditPoint?: return "A roll needs two clips that touch."
        case .noMarks?: return "Mark in and out on the timeline first."
        case .trackLocked?: return "A track it needs is locked."
        case .linkedClipInTheWay?: return "A linked clip is in the way."
        case .syncLockedClipInTheWay?: return "A clip on a sync-locked track is in the way."
        case .wrongTrackKind?: return "That kind of media can't go on that track."
        case .noSuchTrack?: return "Choose a track that fits the media."
        case .outOfRange?: return "That doesn't fit: the marked part is too short, or the speed would be too far off."
        default: return "That edit can't be done here."
        }
    }
}
