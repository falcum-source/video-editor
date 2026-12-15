import Foundation

// Adjustment layers (as in Premiere): a clip on a video track with no picture of its own. Over its range, the
// compositor takes everything drawn under it so far (the lower tracks) as its picture, runs the layer's effects,
// colour (with its look and grade), masks and transform on it, and mixes the result back by the layer's opacity
// and blend mode. Its media item has kind `.adjustment`, no file and no length (like a title): it is moved,
// trimmed, cut, copied and faded like any clip.

extension MediaItem {
    /// No file behind it: a title, an adjustment layer or a nested sequence.
    public var hasFile: Bool { kind != .title && kind != .adjustment && kind != .sequence }
    /// Can be stretched to any length (and a new clip of it gets `Project.stillDuration`): a picture, a title or
    /// an adjustment layer.
    public var hasNoLength: Bool { kind == .image || kind == .title || kind == .adjustment }
}

extension Project {
    /// Whether a clip is an adjustment layer.
    public func isAdjustmentLayer(_ clip: Clip) -> Bool { mediaItem(clip.mediaID)?.kind == .adjustment }

    /// Puts an adjustment layer on a video track. It is a clip like any other: moved, trimmed and cut the same way.
    /// Each one gets a media item of its own (named "Adjustment layer"), as a title does.
    @discardableResult
    public mutating func insertAdjustmentLayer(at start: Time, duration: Time = Project.stillDuration, track trackID: UUID,
                                               mode: PlaceMode = .nearestFree) throws -> Clip {
        let t = try trackIndex(trackID)
        guard tracks[t].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let item = MediaItem(name: "Adjustment layer", kind: .adjustment, fileName: "", duration: .zero)
        let length = max(frame, settings.frameRate.floor(duration))
        media.append(item)
        var clip = Clip(mediaID: item.id, start: start, duration: length)
        // Drawn the frame's size: scale 1 leaves what is under it where it is.
        clip.transform.fit = .fit
        return place(clip, track: t, mode: mode)
    }
}
