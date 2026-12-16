import Foundation

extension Project {
    /// Changes the frame's size, the frame rate, or both, after the project was made (an old 30 fps project moved
    /// to 60…). nil keeps that one as it is. With a new frame rate every clip and marker moves to the nearest frame
    /// of it: clips keep their order and never overlap (one pushed a frame later where two would touch the same
    /// frame), stay at least a frame long and inside their media, and fades and transitions stay on frames.
    /// Keyframes are kept: they are in the clip's own media time, not on the timeline's frames. Throws
    /// `EditError.outOfRange` for a size that isn't positive.
    /// Nested sequences move to the new frames too, and their media items take the new size and rate.
    public mutating func changeSettings(size: (width: Int, height: Int)? = nil, rate: FrameRate? = nil) throws {
        var changed = false
        if let size {
            guard size.width > 0, size.height > 0 else { throw EditError.outOfRange }
            if size.width != settings.width || size.height != settings.height {
                settings.width = size.width
                settings.height = size.height
                // Picked by hand: the first video put in an empty project no longer replaces it.
                settings.sizeChosen = true
                changed = true
            }
        }
        if let rate, rate != settings.frameRate {
            adoptFrameRate(rate)
            changed = true
        }
        if changed, !nested.isEmpty { refreshNestedMedia() }
    }

    /// Moves to a new frame rate: every timeline (nested sequences too), its markers and the in and out marks go to
    /// its frames. Nested sequences' media items are left to `refreshNestedMedia`.
    mutating func adoptFrameRate(_ rate: FrameRate) {
        settings.frameRate = rate
        snapToFrames()
        // Snapped track by track, linked clips can come out of step: those links come apart, as when pasting.
        repairLinks()
        // The sequence being edited is `tracks` here (just snapped); its stored copy is replaced when it is taken
        // back.
        for i in nested.indices where nested[i].id != focusedSequence {
            var view = self
            view.tracks = nested[i].tracks
            view.nested = []
            view.snapToFrames()
            view.repairLinks()
            nested[i].tracks = view.tracks
        }
        snapMarksToFrames()
    }

    /// Puts the timeline's and the media files' in and out marks back on the project's frames, as setting them does
    /// (an out mark at or before its in mark is dropped). Their order in `sourceMarks` is kept.
    mutating func snapMarksToFrames() {
        let marksIn = inPoint, marksOut = outPoint
        inPoint = nil; outPoint = nil
        if let o = marksOut { setOutPoint(o) }
        if let i = marksIn { setInPoint(i) }
        for marks in sourceMarks {
            sourceMarks.removeAll { $0.mediaID == marks.mediaID }
            if let o = marks.outPoint { try? setSourceOut(marks.mediaID, o) }
            if let i = marks.inPoint { try? setSourceIn(marks.mediaID, i) }
        }
    }

    /// Puts every clip and marker back on the project's frames (after its frame rate changed).
    mutating func snapToFrames() {
        let rate = settings.frameRate
        for t in tracks.indices {
            var cursor = Time.zero
            for c in tracks[t].clips.indices {
                var clip = tracks[t].clips[c]
                // A nested sequence's own time is on the project's frames too, so a compound clip starts in it on one.
                let isSequence = mediaItem(clip.mediaID)?.kind == .sequence
                if isSequence { clip.sourceStart = max(.zero, rate.snap(clip.sourceStart)) }
                let start = max(rate.snap(clip.start), cursor)
                var length = max(rate.snap(clip.end) - start, frame)
                if let source = sourceLength(of: clip) {
                    // Never more frames than the media has left after where the clip starts in it.
                    let available = framesFromSourceStart(clip, mediaLength: source)
                    if available >= 1 {
                        length = min(length, Time(flicks: available * frame.flicks))
                    } else {
                        // Less than a frame left (the clip was its media's last frame at the old rate): it starts
                        // that much earlier in the media instead.
                        // That much is what a frame of it plays (its speed ramp included).
                        length = frame
                        clip.duration = frame
                        clip.sourceStart = max(.zero, source - clip.sourceDuration)
                        // In a nested sequence, on one of its frames (its end needn't be on one).
                        if isSequence { clip.sourceStart = rate.floor(clip.sourceStart) }
                    }
                }
                clip.start = start
                clip.duration = length
                clampFades(&clip)
                if var transition = clip.transitionIn {
                    transition.duration = max(frame, rate.floor(transition.duration))
                    clip.transitionIn = transition
                }
                tracks[t].clips[c] = clip
                cursor = clip.end
            }
        }
        for i in markers.indices { markers[i].time = max(.zero, rate.snap(markers[i].time)) }
        markers.sort { $0.time < $1.time }
    }
}
