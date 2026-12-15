import XCTest
@testable import EditorCore

final class LoudnessTests: XCTestCase {
    func testPlainClipIsFlat() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.volume = 0.5 }
        let points = p.clip(clip.id)!.loudness()
        XCTAssertEqual(points, [LoudnessPoint(time: .zero, gain: 0.5), LoudnessPoint(time: s(10), gain: 0.5)])
    }

    func testFadesAndKeyframesMultiply() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.fadeIn = s(2); $0.fadeOut = s(2) }
        try p.setKeyframe(.volume, of: clip.id, at: s(4), value: 0)
        try p.setKeyframe(.volume, of: clip.id, at: s(6), value: 2)
        let points = p.clip(clip.id)!.loudness()
        func gain(_ t: Double) -> Double? { points.first { $0.time == s(t) }?.gain }
        XCTAssertEqual(gain(0), 0)       // fading in from silence
        XCTAssertEqual(gain(2), 0)       // keyframe value 0 before the first keyframe
        XCTAssertEqual(gain(6), 2)
        XCTAssertEqual(gain(8), 2)       // fade out starts
        XCTAssertEqual(gain(10), 0)
        XCTAssertEqual(points.map(\.time), points.map(\.time).sorted())
    }

    func testSilentStartIsStillHeardLater() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.volume = 0 }
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0)
        try p.setKeyframe(.volume, of: clip.id, at: s(3), value: 1)
        XCTAssertEqual(p.clip(clip.id)!.loudness().last?.gain, 1)
    }

    func testEasedKeyframesAreFollowed() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0, easing: .easeInOut)
        try p.setKeyframe(.volume, of: clip.id, at: s(2), value: 1)
        let c = p.clip(clip.id)!
        let between = c.loudness().filter { $0.time > s(1) && $0.time < s(2) }
        XCTAssertGreaterThan(between.count, 10)
        for point in between { XCTAssertEqual(point.gain, c.volume(at: point.time), accuracy: 1e-9) }
    }

    func testTransitionWindowsExtendTheCurve() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let points = p.clip(clip.id)!.loudness(rise: TimeRange(start: s(-0.5), duration: s(1)),
                                               fall: TimeRange(start: s(9.5), duration: s(1)))
        XCTAssertEqual(points.first, LoudnessPoint(time: s(-0.5), gain: 0))
        XCTAssertEqual(points.last, LoudnessPoint(time: s(10.5), gain: 0))
        XCTAssertEqual(points.first { $0.time == s(0.5) }?.gain, 1)
    }
}
