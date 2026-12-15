import Foundation

// Auto reframe: a wide clip in a tall project (16:9 into 9:16 for TikTok and Shorts) filled to the frame and moved
// so the subject stays in it. The app finds the subject per frame (faces, else what draws the eye: Vision's
// attention saliency) and gives it here as a `TrackedPath` (only the boxes' centres count) in the clip's media time.

extension Project {
    /// How long the reframing's smoothing reaches (seconds, one standard deviation) at a smoothness 0 … 100.
    public static func reframeSmoothing(_ smoothness: Double) -> Double {
        let s = smoothness.isFinite ? min(max(smoothness, 0), 100) : 50
        return 0.15 + s / 100 * 1.35
    }

    /// The position that puts a point of the clip's picture (from its centre, in picture widths and heights) in the
    /// middle of the frame, kept so the picture still covers the frame (`fill`, the clip's plain scale, no turn).
    public func centringPosition(of clip: Clip, pictureX px: Double, pictureY py: Double) -> (x: Double, y: Double) {
        let picture = pictureSize(of: clip), base = fitScale(of: clip)
        let scale = clip.transform.scale
        // The picture's size in frame widths and heights.
        let w = picture.width * base.x * scale / Double(settings.width)
        let h = picture.height * base.y * scale / Double(settings.height)
        let reachX = max(0, (w - 1) / 2), reachY = max(0, (h - 1) / 2)
        return (min(max(-px * w, -reachX), reachX), min(max(-py * h, -reachY), reachY))
    }

    /// Fills the frame with the clip (`FitMode.fill`) and keyframes its position so the subject stays in the
    /// middle as far as the picture allows, smoothed by `smoothness` (0 follows every move … 100 calmest). Its
    /// position keyframes are replaced; its scale and turn are left as they are (its plain values are used).
    /// No subject at all: the picture is centred. One edit.
    public mutating func autoReframe(_ clipID: UUID, subject: TrackedPath, smoothness: Double = 50) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        var clip = tracks[at.track].clips[at.clip]
        clip.transform.fit = .fill
        clip.keyframes.x = []
        clip.keyframes.y = []
        clip.keyframes.motionPath = nil   // the subject's own path, not a curve through it
        let path = subject.clipped(to: clip.sourceRange.start...clip.sourceRange.end)
            .smoothed(seconds: Project.reframeSmoothing(smoothness))
        if path.isEmpty {
            clip.transform.x = 0; clip.transform.y = 0
        } else {
            let places = path.samples.map { (time: $0.time, at: centringPosition(of: clip, pictureX: $0.box.centerX, pictureY: $0.box.centerY)) }
            let xs = KeyframeReducer.reduce(places.map { ($0.time, $0.at.x) }, tolerance: Project.trackTolerance * 2)
            let ys = KeyframeReducer.reduce(places.map { ($0.time, $0.at.y) }, tolerance: Project.trackTolerance * 2)
            // A subject that stays put needs no animation.
            func settle(_ keys: [Keyframe]) -> (value: Double, keys: [Keyframe]) {
                let values = keys.map(\.value)
                if let lo = values.min(), let hi = values.max(), hi - lo <= Project.trackTolerance * 2 { return ((lo + hi) / 2, []) }
                return (keys.first?.value ?? 0, keys)
            }
            let x = settle(xs), y = settle(ys)
            clip.transform.x = x.value; clip.keyframes.x = x.keys
            clip.transform.y = y.value; clip.keyframes.y = y.keys
        }
        tracks[at.track].clips[at.clip] = clip
    }
}
