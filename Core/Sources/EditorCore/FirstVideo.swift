import Foundation

extension FrameRate {
    /// The rates a project can have, slowest first.
    public static let standard: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60]

    /// The standard rate nearest to a file's own (a phone's 59.98 is 59.94, a 120 fps slow-motion file 60).
    public static func nearestStandard(to fps: Double) -> FrameRate {
        guard fps.isFinite, fps > 0 else { return .fps30 }
        return standard.min { abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps) } ?? .fps30
    }
}

extension Project {
    /// Makes an empty project match the first video put in it: its frame rate (snapped to a standard one), so a
    /// 60 fps recording plays at 60 and not at the default 30, and, while the size is still the default nobody
    /// picked (`ProjectSettings.sizeChosen` false and 1920 × 1080), its upright size (even numbers, as encoders
    /// need). Does nothing once the timeline has a clip, or for anything but a video, or inside a nested sequence
    /// (the main timeline, not in that view, would stay on the old frames). Call it before placing the video, in
    /// the same edit, so it is one undo step with it. True if anything changed.
    @discardableResult
    public mutating func matchFirstVideo(_ item: MediaItem) -> Bool {
        guard isEmpty, focusedSequence == nil, item.kind == .video else { return false }
        var next = settings
        if let rate = item.frameRate { next.frameRate = FrameRate.nearestStandard(to: rate.framesPerSecond) }
        if !next.sizeChosen, next.width == ProjectSettings.defaultWidth, next.height == ProjectSettings.defaultHeight,
           item.width > 0, item.height > 0 {
            next.width = max(2, item.width / 2 * 2)
            next.height = max(2, item.height / 2 * 2)
            // From here the size is the project's own: a later first video (after everything was deleted) keeps it.
            next.sizeChosen = true
        }
        guard next != settings else { return false }
        let rate = next.frameRate
        next.frameRate = settings.frameRate
        settings = next
        // No clips, but markers, marks and nested sequences may be there already: they go to the new frames.
        if rate != settings.frameRate { adoptFrameRate(rate) }
        if !nested.isEmpty { refreshNestedMedia() }
        return true
    }
}
