import EditorCore
import Foundation

// Stage 2 for the screens: titles, transitions, markers. Fades and colour need nothing new: change
// `fadeIn`, `fadeOut` and `color` of the selected clip with `adjustSelection` (the core keeps them in range).
extension EditorModel {
    /// A new title at the playhead, on the highest unlocked video track above the lowest one (a video track is
    /// added for it when there is none), selected. One undo step. False if it couldn't be placed.
    @discardableResult
    func addTitle(_ content: TitleContent = TitleContent()) -> Bool {
        let time = player.time
        var made: UUID?
        let done = edit("Add title") { project in
            let videos = project.videoTracks
            var track = videos.dropFirst().last(where: { !$0.locked })?.id
            if track == nil { track = project.addTrack(.video) }
            guard let track else { throw EditError.trackLocked }
            made = try project.insertTitle(content, inTrack: track, at: time).id
        }
        if done, let made { selection = made }
        if !done { message = "Couldn't add a title here." }
        return done
    }

    /// The words and look of the selected title. Fast calls while typing are fine: each is its own undo step only
    /// when something changed. For typing, prefer one `beginDrag()` … `endDrag("Edit title")` around the editing.
    func setSelectedTitle(_ content: TitleContent) {
        guard let id = selection else { return }
        edit("Edit title") { try $0.setTitle(id, content) }
    }

    /// Whether a clip can have a transition from the clip before it: it touches that clip on its track.
    func canHaveTransition(_ clipID: UUID) -> Bool {
        for track in project.tracks {
            guard let i = track.clips.firstIndex(where: { $0.id == clipID }) else { continue }
            return i > 0 && track.clips[i - 1].end == track.clips[i].start && !track.locked
        }
        return false
    }

    /// Gives a clip a transition from the clip before it (nil takes it away). Its length is kept within both
    /// clips; read the clip's `transitionIn` back for the length it got.
    @discardableResult
    func setTransition(_ transition: Transition?, for clipID: UUID) -> Bool {
        edit(transition == nil ? "Remove transition" : "Transition") { try $0.setTransition(clipID, transition) }
    }

    /// The transitions that play on a track, with where they are: for drawing them on the timeline.
    func playedTransitions(onTrack trackID: UUID) -> [PlayedTransition] {
        guard let index = project.tracks.firstIndex(where: { $0.id == trackID }) else { return [] }
        return project.playedTransitions(trackIndex: index)
    }

    // MARK: Markers

    /// A marker at the playhead.
    @discardableResult
    func addMarker(name: String = "", color: MarkerColor = .blue) -> Marker? {
        let time = player.time
        var made: Marker?
        edit("Add marker") { made = $0.addMarker(at: time, name: name, color: color) }
        return made
    }

    func updateMarker(_ id: UUID, _ change: (inout Marker) -> Void) {
        edit("Change marker") { $0.updateMarker(id, change) }
    }

    func removeMarker(_ id: UUID) {
        edit("Remove marker") { $0.removeMarker(id) }
    }

    /// Moves the playhead to the next marker after it (or the previous one before it). False when there is none.
    @discardableResult
    func goToMarker(forward: Bool) -> Bool {
        let now = player.time
        guard let marker = forward ? project.marker(after: now) : project.marker(before: now) else { return false }
        player.seek(to: marker.time)
        return true
    }
}
