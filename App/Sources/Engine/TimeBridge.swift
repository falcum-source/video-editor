import CoreMedia
import EditorCore

// The core counts time in flicks; AVFoundation takes the same number as a CMTime with flicks as its timescale, so
// nothing is rounded on the way.
extension Time {
    var cm: CMTime { CMTime(value: flicks, timescale: CMTimeScale(Time.perSecond)) }

    init(_ time: CMTime) {
        guard time.isNumeric else { self = .zero; return }
        self.init(flicks: time.convertScale(CMTimeScale(Time.perSecond), method: .roundHalfAwayFromZero).value)
    }
}

extension TimeRange {
    var cm: CMTimeRange { CMTimeRange(start: start.cm, duration: duration.cm) }
}

extension FrameRate {
    /// One frame's length the way AVFoundation likes it (1001/30000 for 29.97).
    var frameCM: CMTime { CMTime(value: denominator, timescale: CMTimeScale(clamping: numerator)) }
}
