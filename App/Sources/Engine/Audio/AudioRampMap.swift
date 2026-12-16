import EditorCore

/// The exact stretches inserted on every microphone and send. A nonlinear
/// speed ramp is approximated by straight stretches in an AV composition.
/// Mapping a bleep through the ideal curve can expose the start or end of
/// a word on a steep ramp. This map is needed only while building the lanes.
struct AudioRampMap {
    let pieces: [RemapPiece]
    private let mediaLength: Time

    init?(_ clip: Clip, before: Time, after: Time, mediaLength: Time, hold: PictureHold, step: Time) {
        guard clip.speedRamp != nil, !clip.freeze else { return nil }
        self.mediaLength = mediaLength
        // Held intervals are silent. The remaining sources increase in
        // playback order, including in a reversed copy.
        let mapped = hold.pieces(clip, before: before, after: after, length: mediaLength, step: step)
        pieces = mapped.contains(where: \.hold) ? mapped.filter { !$0.hold } : mapped
    }

    /// Outside the played media, retain the full word's original phase.
    /// The lane subsequently clips it to the audible transition handles.
    func timelineTime(atSource source: Time) -> Time? {
        guard let first = pieces.first else { return nil }
        let point = first.reversedFile ? mediaLength - source : source
        var low = 0, high = pieces.count
        while low < high {
            let mid = low + (high - low) / 2
            if pieces[mid].source.end < point { low = mid + 1 } else { high = mid }
        }
        guard low < pieces.count else { return nil }
        let piece = pieces[low]
        guard point >= piece.source.start else { return nil }
        if point == piece.source.end { return piece.timeline.end }
        let progress = (point - piece.source.start).seconds / piece.source.duration.seconds
        return piece.timeline.start + piece.timeline.duration.scaled(by: progress)
    }
}
