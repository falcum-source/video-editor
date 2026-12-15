import Foundation

// Moving pictures (animated GIF, APNG, animated WebP) are pictures (`MediaKind.image`) with `MediaItem.animation`:
// like any picture they can be any length; their frames play by the clip's own clock (`Clip.sourceTime(at:)`, so
// a clip cut in two goes on where it was, and speed plays them faster), looping as the file says.

/// The frame timing of a moving picture.
public struct StillAnimation: Hashable, Codable, Sendable {
    /// How long each frame shows, in order.
    public var frameDurations: [Time]
    /// How many times it plays; 0 for ever. After the last time its last frame stays.
    public var loopCount: Int

    /// Browsers show frames given no time (or almost none) for a tenth of a second; so does this.
    public static let shortestFrame = Time(seconds: 0.02), standIn = Time(seconds: 0.1)

    public init(frameDurations: [Time], loopCount: Int = 0) {
        self.frameDurations = frameDurations.map { $0 < StillAnimation.shortestFrame ? StillAnimation.standIn : $0 }
        self.loopCount = max(0, loopCount)
    }

    private enum CodingKeys: String, CodingKey { case frameDurations, loopCount }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(frameDurations: try c.decodeIfPresent([Time].self, forKey: .frameDurations) ?? [],
                  loopCount: try c.decodeIfPresent(Int.self, forKey: .loopCount) ?? 0)
    }

    public var frameCount: Int { frameDurations.count }
    /// One time through.
    public var loopLength: Time { frameDurations.reduce(.zero, +) }
    /// It moves at all (more than one frame).
    public var isAnimated: Bool { frameDurations.count > 1 && loopLength > .zero }

    /// The frame shown a time into the animation (negative: the first).
    public func frameIndex(at time: Time) -> Int {
        guard isAnimated, time > .zero else { return 0 }
        let loop = loopLength.flicks
        let played = time.flicks / loop
        if loopCount > 0, played >= Int64(loopCount) { return frameDurations.count - 1 }
        var t = time.flicks % loop
        for (i, d) in frameDurations.enumerated() {
            if t < d.flicks { return i }
            t -= d.flicks
        }
        return frameDurations.count - 1
    }
}

extension Project {
    /// The frame of a moving picture a clip shows at a timeline time (0 for anything else).
    public func animationFrame(of clip: Clip, at time: Time) -> Int {
        guard let animation = mediaItem(clip.mediaID)?.animation else { return 0 }
        return animation.frameIndex(at: clip.sourceTime(at: time))
    }
}
