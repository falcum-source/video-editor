import Foundation

extension Project {
    /// Changes the frame's size, the frame rate, or both, after the project was made (an old 30 fps project moved
    /// to 60…). nil keeps that one as it is. With a new frame rate every clip and marker moves to the nearest frame
    /// of it: clips keep their order and never overlap (one pushed a frame later where two would touch the same
    /// frame), stay at least a frame long and inside their media, and fades and transitions stay on frames.
    /// Keyframes are kept: they are in the clip's own media time, not on the timeline's frames. Throws
    /// `EditError.outOfRange` for a size that isn't positive.
    public mutating func changeSettings(size: (width: Int, height: Int)? = nil, rate: FrameRate? = nil) throws {
        if let size {
            guard size.width > 0, size.height > 0 else { throw EditError.outOfRange }
            if size.width != settings.width || size.height != settings.height {
                settings.width = size.width
                settings.height = size.height
                // Picked by hand: the first video put in an empty project no longer replaces it.
                settings.sizeChosen = true
            }
        }
        guard let rate, rate != settings.frameRate else { return }
        settings.frameRate = rate
        snapToFrames()
    }

    /// Puts every clip and marker back on the project's frames (after its frame rate changed).
    mutating func snapToFrames() {
        let rate = settings.frameRate
        for t in tracks.indices {
            var cursor = Time.zero
            for c in tracks[t].clips.indices {
                var clip = tracks[t].clips[c]
                let start = max(rate.snap(clip.start), cursor)
                var length = max(rate.snap(clip.end) - start, frame)
                if let source = sourceLength(of: clip) {
                    // Never more frames than the media has left after where the clip starts in it.
                    let available = frames(in: source - clip.sourceStart, speed: clip.speed)
                    if available >= 1 {
                        length = min(length, Time(flicks: available * frame.flicks))
                    } else {
                        // Less than a frame left (the clip was its media's last frame at the old rate): it starts
                        // that much earlier in the media instead.
                        length = frame
                        clip.sourceStart = max(.zero, source - frame.scaled(by: clip.speed))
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
