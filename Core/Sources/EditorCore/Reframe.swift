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
    /// position keyframes are replaced; its turn is left as it is, and its scale too unless `zoom` is given.
    /// No subject at all: the picture is centred. One edit.
    ///
    /// `zoom`: the share of the frame's height the subject should fill (0.2 … 0.9). The picture is then also
    /// scaled, never below filling the frame and at most 4×, from the subject's (smoothed) size, and its scale
    /// keyframes replaced; the position follows at each moment's scale. nil keeps the scale as it is.
    public mutating func autoReframe(_ clipID: UUID, subject: TrackedPath, smoothness: Double = 50, zoom: Double? = nil) throws {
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
        let share = zoom.flatMap { $0.isFinite ? min(max($0, 0.2), 0.9) : nil }
        if share != nil { clip.keyframes.scale = [] }
        if path.isEmpty {
            clip.transform.x = 0; clip.transform.y = 0
            if share != nil { clip.transform.scale = 1 }
        } else {
            // The picture's height in frame heights at its plain fill.
            let tall = pictureSize(of: clip).height * fitScale(of: clip).y / Double(settings.height)
            let scales: [Double] = path.samples.map { sample in
                guard let share else { return clip.transform.scale }
                return min(max(share / max(sample.box.height * tall, 1e-6), 1), 4)
            }
            let places = path.samples.indices.map { i -> (time: Time, at: (x: Double, y: Double)) in
                var scaled = clip
                scaled.transform.scale = scales[i]
                let b = path.samples[i].box
                return (path.samples[i].time, centringPosition(of: scaled, pictureX: b.centerX, pictureY: b.centerY))
            }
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
            if share != nil {
                let zoomed = settle(KeyframeReducer.reduce(zip(path.samples, scales).map { ($0.0.time, $0.1) },
                                                           tolerance: Project.trackTolerance * 2))
                clip.transform.scale = zoomed.value; clip.keyframes.scale = zoomed.keys
            }
        }
        tracks[at.track].clips[at.clip] = clip
    }
}
