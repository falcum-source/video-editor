import Foundation

/// Standard type only. Reserve a fixed readout so crossing 0 dB never moves
/// the track under a finger. The automation diamond sits outside this layout.
struct MixerSliderFrames {
    let title: CGRect
    let slider: CGRect
    let reset: CGRect

    init(width: CGFloat) {
        let gap: CGFloat = 8
        let titleWidth: CGFloat = 52
        let resetWidth: CGFloat = 68
        let trackWidth = width - titleWidth - 2 * gap - resetWidth
        let resetTop: CGFloat = width < titleWidth + resetWidth ? 44 : 0
        title = CGRect(x: 0, y: 0, width: titleWidth, height: 44)
        reset = CGRect(x: width - resetWidth, y: resetTop, width: resetWidth, height: 44)
        slider = trackWidth >= 100
            ? CGRect(x: titleWidth + gap, y: 0, width: trackWidth, height: 44)
            : CGRect(x: 0, y: resetTop + 44, width: width, height: 44)
    }
}
