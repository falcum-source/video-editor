import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MotionDisplayTests: XCTestCase {
    private let media = MediaItem(name: "Original", kind: .video, fileName: "recording.mov",
                                  duration: Time(seconds: 20), frameRate: .fps60, hasAudio: false)

    func testStationaryPictureKeepsOutlineAcrossScrubsButTracksRelinksAndEdits() {
        var item = media
        item.width = 1920
        item.height = 1080
        var clip = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        let size = CGSize(width: 320, height: 180)
        let original = MotionDisplay(clip: clip, time: .zero, media: item, projectWidth: 1280)
        for frame in 0..<480 {
            let time = FrameRate.fps60.time(ofFrame: Int64(frame))
            XCTAssertEqual(MotionDisplay(clip: clip, time: time, media: item, projectWidth: 1280), original)
        }
        item.width = 1080
        item.height = 1920
        let portrait = MotionDisplay(clip: clip, time: .zero, media: item, projectWidth: 1280)
        XCTAssertNotEqual(original, portrait)
        let frame = MotionFrame(size: size, media: portrait.media, projectWidth: 1280, transform: portrait.transform)
        XCTAssertEqual(frame.corners[0].x, 109.375, accuracy: 0.0001)
        XCTAssertEqual(frame.corners[0].y, 0, accuracy: 0.0001)
        clip.transform.fit = .original
        let actual = MotionDisplay(clip: clip, time: .zero, media: item, projectWidth: 1280)
        XCTAssertNotEqual(portrait, actual)
        XCTAssertNotEqual(actual, MotionDisplay(clip: clip, time: .zero, media: item, projectWidth: 1920))
    }

    func testScrubbingMotionInEitherDirectionUsesTheExactSourceTransform() {
        var clip = Clip(mediaID: media.id, start: Time(seconds: 5), duration: Time(seconds: 3), sourceStart: Time(seconds: 1))
        clip.keyframes.motionPath = MotionPathSettings()
        clip.keyframes.x = [Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 5), value: 0.3)]
        clip.keyframes.y = [Keyframe(time: .zero, value: -0.2), Keyframe(time: Time(seconds: 5), value: 0.1)]
        clip.keyframes.scale = [Keyframe(time: .zero, value: 1), Keyframe(time: Time(seconds: 5), value: 2)]
        for reversed in [false, true] {
            clip.reversed = reversed
            var previous: MotionDisplay?
            for frame in [1, 30, 89, 178, 43, 5] {
                let time = clip.start + FrameRate.fps60.time(ofFrame: Int64(frame))
                let next = MotionDisplay(clip: clip, time: time, media: media, projectWidth: 1280)
                XCTAssertEqual(next.transform, clip.transform(at: time))
                XCTAssertNotEqual(previous, next)
                previous = next
            }
        }
    }
}
