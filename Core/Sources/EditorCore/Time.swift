import Foundation

/// A point or length in time, counted in flicks (1/705 600 000 s). Every common frame rate (24, 25, 30, 50, 60, 120
/// and the NTSC ones such as 30000/1001) and audio sample rate divides a second into a whole number of flicks, so
/// edits add up exactly, with no rounding drift over a long timeline.
public struct Time: Hashable, Comparable, Codable, Sendable {
    public static let perSecond: Int64 = 705_600_000
    public static let zero = Time(flicks: 0)

    public var flicks: Int64

    public init(flicks: Int64) { self.flicks = flicks }
    public init(seconds: Double) { flicks = Int64((seconds * Double(Time.perSecond)).rounded()) }

    public var seconds: Double { Double(flicks) / Double(Time.perSecond) }

    public init(from decoder: Decoder) throws { flicks = try decoder.singleValueContainer().decode(Int64.self) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(flicks)
    }

    public static func < (a: Time, b: Time) -> Bool { a.flicks < b.flicks }
    public static func + (a: Time, b: Time) -> Time { Time(flicks: a.flicks + b.flicks) }
    public static func - (a: Time, b: Time) -> Time { Time(flicks: a.flicks - b.flicks) }
    public static func += (a: inout Time, b: Time) { a.flicks += b.flicks }
    public static func -= (a: inout Time, b: Time) { a.flicks -= b.flicks }
    public static prefix func - (a: Time) -> Time { Time(flicks: -a.flicks) }

    /// This length stretched or squeezed, e.g. a clip's length on the timeline times its speed is its length in the source.
    public func scaled(by factor: Double) -> Time { Time(flicks: Int64((Double(flicks) * factor).rounded())) }

    public func clamped(_ low: Time, _ high: Time) -> Time { high < low ? low : min(max(self, low), high) }
}

public struct TimeRange: Hashable, Codable, Sendable {
    public var start: Time
    public var duration: Time

    public init(start: Time, duration: Time) { self.start = start; self.duration = duration }
    public init(start: Time, end: Time) { self.start = start; duration = end - start }

    public var end: Time { start + duration }
    public var isEmpty: Bool { duration <= .zero }
    public func contains(_ t: Time) -> Bool { t >= start && t < end }
    public func overlaps(_ other: TimeRange) -> Bool { start < other.end && other.start < end }
}

/// Frames per second as a fraction, so 29.97 is exactly 30000/1001.
public struct FrameRate: Hashable, Codable, Sendable {
    public var numerator: Int64
    public var denominator: Int64

    public init(_ numerator: Int64, _ denominator: Int64 = 1) {
        self.numerator = max(1, numerator)
        self.denominator = max(1, denominator)
    }

    public static let fps24 = FrameRate(24), fps25 = FrameRate(25), fps30 = FrameRate(30)
    public static let fps50 = FrameRate(50), fps60 = FrameRate(60)
    public static let ntsc24 = FrameRate(24000, 1001), ntsc30 = FrameRate(30000, 1001), ntsc60 = FrameRate(60000, 1001)

    public var framesPerSecond: Double { Double(numerator) / Double(denominator) }

    /// One frame's length.
    public var frame: Time { Time(flicks: max(1, Time.perSecond * denominator / numerator)) }

    public func frameIndex(at time: Time) -> Int64 { Int64((Double(time.flicks) / Double(frame.flicks)).rounded(.down)) }
    public func time(ofFrame index: Int64) -> Time { Time(flicks: index * frame.flicks) }

    /// The nearest frame boundary. Edits land on frames, as in any editor.
    public func snap(_ time: Time) -> Time {
        let f = frame.flicks
        return Time(flicks: Int64((Double(time.flicks) / Double(f)).rounded()) * f)
    }
    public func floor(_ time: Time) -> Time {
        let f = frame.flicks
        return Time(flicks: Int64((Double(time.flicks) / Double(f)).rounded(.down)) * f)
    }
    public func ceil(_ time: Time) -> Time {
        let f = frame.flicks
        return Time(flicks: Int64((Double(time.flicks) / Double(f)).rounded(.up)) * f)
    }

    /// "00:01:23:12" (hours, minutes, seconds, frames).
    public func timecode(_ time: Time) -> String {
        let perSecond = Int64(framesPerSecond.rounded())
        let total = max(0, frameIndex(at: time))
        let frames = total % perSecond, s = total / perSecond
        func two(_ n: Int64) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return "\(two(s / 3600)):\(two(s / 60 % 60)):\(two(s % 60)):\(two(frames))"
    }
}
