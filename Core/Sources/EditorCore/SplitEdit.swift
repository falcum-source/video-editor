import Foundation

// Split edits (Premiere's J cut and L cut): one edge of a linked clip moved on its own, so a sound starts before
// its picture or goes on after it. The two clips must then differ in place and length, which a link group never
// does (Links.swift), so the link is let go of: the picture is silenced and the sound clip plays on its own, still
// in step with the picture's moment of the media.

extension Project {
    /// Drags one edge of a clip without its linked clips. A linked clip is unlinked first (a picture whose sound is
    /// a clip of its own stays silent); the edge then moves as `trimStart` / `trimEnd` move it. One edit.
    @discardableResult
    public mutating func trimEdgeAlone(_ clipID: UUID, atStart: Bool, to time: Time) throws -> Clip {
        try transact { p in
            let at = try p.located(clipID)
            guard !p.tracks[at.track].locked else { throw EditError.trackLocked }
            if let link = p.tracks[at.track].clips[at.clip].linkID { p.dissolveLink(link) }
            return atStart ? try p.trimStart(clipID, to: time) : try p.trimEnd(clipID, to: time)
        }
    }
}
