import EditorCore
import Foundation

extension Track {
    /// Count the leading gap and internal gaps. The tail after the last clip is not an edit.
    var timelineGapCount: Int {
        var count = 0
        var end = Time.zero
        for clip in clips {
            if clip.start > end { count += 1 }
            end = max(end, clip.end)
        }
        return count
    }
}

extension EditorModel {
    /// Close gaps on this track in the open sequence. Core moves later clips on
    /// linked tracks too, skipping individual gaps where that would collide.
    @discardableResult
    func closeGaps(on trackID: UUID) -> Int {
        guard !isDragging, !isRecordingVoiceOver, let track = project.track(trackID) else { return 0 }
        let count = track.timelineGapCount
        guard count > 0 else { return 0 }
        player.pause()
        var closed = 0
        guard proEdit("Close gaps on \(track.name)", { project in
            closed = try project.closeGaps(on: trackID)
        }) else { return 0 }
        if closed < count {
            let reason = "A linked track is locked or has a clip in the way."
            message = closed == 0 ? "No gaps closed on \(track.name). \(reason)"
                : "Closed \(closed) of \(count) gaps on \(track.name). \(reason)"
        }
        return closed
    }
}
