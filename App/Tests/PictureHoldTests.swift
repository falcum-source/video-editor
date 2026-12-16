import EditorCore
import XCTest
@testable import Editor

final class PictureHoldTests: XCTestCase {
    func testHighSpeedFreezeCannotAdvanceDuringStill() throws {
        let length = Time(seconds: 4)
        for rate in [FrameRate(120), FrameRate(240)] {
            var project = Project(name: "High speed")
            let item = MediaItem(name: "Replay", kind: .video, fileName: "Replay.mov", duration: length,
                                 width: 1920, height: 1080, frameRate: rate, hasAudio: true)
            project.media = [item]
            let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
            let freeze = try project.freezeFrame(at: Time(seconds: 1), duration: Time(seconds: 2), in: clip.id)
            let step = project.settings.frameRate.frame
            let old = try XCTUnwrap(freeze.remapPieces(mediaLength: length, step: step, holdFrame: FrameRate.fps60.frame).first)
            XCTAssertEqual(old.source.duration.flicks / rate.frame.flicks, rate.numerator / 60)
            let timing = PictureHold(track: TimeRange(start: .zero, duration: length), minimum: rate.frame, nominal: rate.frame)
            let pieces = timing.pieces(freeze, before: step, after: step, length: length, step: step)
            XCTAssertEqual(pieces.count, 1)
            let piece = try XCTUnwrap(pieces.first)
            XCTAssertTrue(piece.hold)
            XCTAssertEqual(piece.source, TimeRange(start: freeze.sourceStart, duration: rate.frame))
            XCTAssertEqual(piece.timeline, TimeRange(start: freeze.start - step, end: freeze.end + step))
            XCTAssertTrue(freeze.muted)
            XCTAssertTrue(project.problems().isEmpty)
        }
    }

    func testFractionalRateRespectsTrackOffsetAndTrimBoundaries() throws {
        let start = Time(seconds: 0.013)
        for rate in [FrameRate.ntsc24, .ntsc30, .ntsc60, FrameRate(120_000, 1001)] {
            let track = TimeRange(start: start, duration: rate.time(ofFrame: 30))
            let timing = PictureHold(track: track, minimum: rate.frame, nominal: rate.frame)
            let sample = start + rate.time(ofFrame: 10)
            let boundary = sample + rate.frame
            let trim = TimeRange(start: sample + rate.frame.scaled(by: 0.7), end: track.end)
            let first = try XCTUnwrap(timing.source(at: trim.start, within: trim))
            XCTAssertEqual(first.start, trim.start)
            XCTAssertGreaterThan(first.duration, .zero)
            XCTAssertLessThanOrEqual(first.end, boundary)
            let next = try XCTUnwrap(timing.source(at: boundary, within: trim))
            XCTAssertEqual(next.start, boundary)
            let last = try XCTUnwrap(timing.source(at: track.end, within: track))
            XCTAssertEqual(last.start, track.end - rate.frame)
            XCTAssertLessThanOrEqual(last.end, track.end)
            XCTAssertNil(timing.source(at: .zero, within: TimeRange(start: .zero, end: start)))
        }
    }

    func testVariableRatePreservesSourceTimestampAndBoundsShortLastFrame() throws {
        let track = TimeRange(start: Time(seconds: 0.003), end: Time(seconds: 7.026))
        let timing = PictureHold(track: track, minimum: Time(seconds: 0.004), nominal: FrameRate.fps30.frame)
        let at = Time(seconds: 3.147)
        let held = try XCTUnwrap(timing.source(at: at, within: track))
        XCTAssertEqual(held.start, at)
        XCTAssertEqual(held.duration, timing.minimum)
        let tail = track.end - Time(seconds: 0.002)
        XCTAssertEqual(timing.source(at: tail, within: track), TimeRange(start: tail, end: track.end))
        XCTAssertEqual(timing.source(at: track.end, within: track)?.end, track.end)
        XCTAssertEqual(timing.source(at: .zero, within: track)?.start, track.start)
        XCTAssertEqual(PictureHold().limit, FrameRate.fps60.frame)
    }

    func testTinyAudioOverrunOnCaptureGridRetainsLastPicture() throws {
        for rate in [FrameRate.fps30, .fps60, .ntsc60, FrameRate(120)] {
            let pictureEnd = rate.time(ofFrame: rate == .fps30 ? 1700 : 3400)
            let length = pictureEnd + Time(seconds: 1.0 / 3000)
            let hold = PictureHold(track: TimeRange(start: .zero, duration: pictureEnd))
            let clip = Clip(mediaID: UUID(), start: .zero, duration: length)
            let tail = try XCTUnwrap(hold.shortTail(clip, mediaLength: length, frame: rate.frame))
            XCTAssertEqual(tail, TimeRange(start: pictureEnd - rate.frame, end: pictureEnd))
            let last = tail.start + rate.frame
            XCTAssertLessThan(last, clip.end)
            let source = tail.start + (last - tail.start).scaled(by: tail.duration.seconds / (clip.end - tail.start).seconds)
            XCTAssertLessThan(source, pictureEnd)
            XCTAssertGreaterThanOrEqual(source, pictureEnd - Time(seconds: 1.0 / 3000))
            if rate == .fps30 { XCTAssertEqual(length, Time(seconds: 56.667)) }
        }
    }

    func testTinyTailLeavesOtherEditsAndLongAudioAlone() {
        let length = Time(seconds: 56.667)
        let hold = PictureHold(track: TimeRange(start: .zero, duration: FrameRate.fps30.time(ofFrame: 1700)))
        let clip = Clip(mediaID: UUID(), start: .zero, duration: length)
        func untouched(_ change: (inout Clip) -> Void) {
            var edit = clip
            change(&edit)
            XCTAssertNil(hold.shortTail(edit, mediaLength: length, frame: FrameRate.fps30.frame))
        }
        untouched { $0.reversed = true }
        untouched { $0.freeze = true }
        untouched { $0.speed = 2 }
        untouched { $0.speedRamp = [SpeedKey(time: .zero, speed: 1)] }
        untouched { $0.duration = length - FrameRate.fps30.frame }
        untouched { $0.start = Time(seconds: 0.01) }
        let longer = length + Time(seconds: 1)
        let audio = Clip(mediaID: clip.mediaID, start: .zero, duration: longer)
        XCTAssertNil(hold.shortTail(audio, mediaLength: longer, frame: FrameRate.fps30.frame))
        let tiny = Clip(mediaID: clip.mediaID, start: .zero, duration: Time(seconds: 0.0005))
        let still = PictureHold(track: TimeRange(start: .zero, duration: Time(seconds: 0.0004)))
        XCTAssertNil(still.shortTail(tiny, mediaLength: tiny.duration, frame: FrameRate.fps30.frame))
    }
}
