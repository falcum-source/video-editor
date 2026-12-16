import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MouthBlurTests: XCTestCase {
    private func fixture(rate: FrameRate = .fps30, speed: Double = 1.5, reversed: Bool = false,
                         ramp: Bool = false, aligned: Bool = false) throws -> (Project, TimelineWord) {
        var p = Project(name: "Live", settings: ProjectSettings(frameRate: rate))
        let length = Time(seconds: 12)
        let camera = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: length,
                               width: 1920, height: 1080, frameRate: .fps30)
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: length, hasAudio: true)
        p.media = [camera, mic]
        let start = rate.time(ofFrame: 30), duration = rate.time(ofFrame: 60)
        var video = Clip(mediaID: camera.id, start: start, duration: duration,
                         sourceStart: Time(seconds: 2), speed: speed)
        video.reversed = reversed
        let audio = Clip(mediaID: mic.id, start: start, duration: duration, sourceStart: Time(seconds: 5))
        p.tracks = [Track(kind: .video, name: "V1", clips: [video]), Track(kind: .audio, name: "A1", clips: [audio])]
        try p.link([video.id, audio.id])
        if ramp {
            _ = try p.setSpeedRamp(video.id, [SpeedKey(time: .zero, speed: 0.75),
                                              SpeedKey(time: rate.time(ofFrame: 50), speed: 1.5)])
        }
        let sound = try XCTUnwrap(p.clip(audio.id))
        let a = sound.sourceTime(at: rate.time(ofFrame: 45) + (aligned ? .zero : Time(seconds: 0.005)))
        let b = sound.sourceTime(at: rate.time(ofFrame: 57))
        let phrase = TranscriptWord(text: "secret", start: min(a, b), duration: max(a, b) - min(a, b))
        let file = Transcript(mediaID: mic.id, locale: "en", words: [phrase])
        let word = try XCTUnwrap(sound.timelineWords(file, trackID: p.audioTracks[0].id).first)
        return (p, word)
    }

    private func mouth(frame: Int64) throws -> PictureBox {
        let face = CGRect(x: frame.isMultiple(of: 2) ? 0.1 : 0.55, y: 0.2, width: 0.3, height: 0.4)
        return try XCTUnwrap(MouthBlur.lips(face: face, points: [
            CGPoint(x: 0.3, y: 0.2), CGPoint(x: 0.7, y: 0.2), CGPoint(x: 0.5, y: 0.3)
        ]))
    }

    func testMovingLipsCoverTheDisplayedSourceFrameThroughReframeRampAndReverse() throws {
        let sourceRate = FrameRate.fps30
        for (rate, speed, reverse, ramp) in [(FrameRate.fps30, 1.5, false, false), (.fps30, 1.5, true, false),
                                            (.fps60, 0.5, false, false), (.ntsc30, 1.0, true, true)] {
            var (p, word) = try fixture(rate: rate, speed: speed, reversed: reverse, ramp: ramp, aligned: reverse)
            let target = try XCTUnwrap(MouthBlur(project: p, word: word))
            var observations = MouthBlur.Observations(target)
            let first = sourceRate.frameIndex(at: target.readRange.start)
            let last = sourceRate.frameIndex(at: target.readRange.end)
            for i in first...last {
                let frame = TimeRange(start: sourceRate.time(ofFrame: i), duration: sourceRate.frame)
                XCTAssertTrue(observations.record(frame: frame, mouths: [try mouth(frame: i)]))
            }
            let path = try XCTUnwrap(observations.path)
            try target.apply(path, to: &p)
            try p.autoReframe(target.clipID, subject: path, zoom: 0.4)
            let video = try XCTUnwrap(p.clip(target.clipID))
            let mask = try XCTUnwrap(video.masks.first)
            XCTAssertEqual(mask.mode, .blur)
            XCTAssertTrue(p.problems().isEmpty, "\(p.problems())")
            for i in 42...60 {
                let time = rate.time(ofFrame: Int64(i)), source = video.sourceTime(at: time)
                let shown = TimeRange(start: time, duration: rate.frame).overlaps(word.range)
                XCTAssertEqual(mask.value(.opacity, at: source), shown ? 1 : 0)
                guard shown else { continue }
                let frame = sourceRate.frameIndex(at: source - (reverse ? Time(flicks: 1) : .zero))
                let box = try mouth(frame: frame)
                XCTAssertEqual(mask.value(.centerX, at: source), box.centerX, accuracy: 0.0001)
                XCTAssertEqual(mask.value(.centerY, at: source), 0.2, accuracy: 0.0001)
                XCTAssertEqual(mask.coverage(x: 1920 * (box.centerX + 0.5), y: 1080 * (box.centerY + 0.5),
                                             pictureWidth: 1920, pictureHeight: 1080, at: source), 1)
            }
        }
    }

    func testIncompleteOrAmbiguousObservationsCannotProduceAMask() throws {
        let (project, word) = try fixture()
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        let start = target.source.start, step = target.nominalFrame
        let box = try mouth(frame: 0)
        for missing in [[PictureBox?](), [nil], [box, box], [box, nil]] {
            var observations = MouthBlur.Observations(target)
            XCTAssertTrue(observations.record(frame: TimeRange(start: start, duration: step), mouths: [box]))
            XCTAssertNil(observations.path)
            XCTAssertFalse(observations.record(frame: TimeRange(start: start + step, duration: step), mouths: missing))
            XCTAssertNil(observations.path)
        }
        var gap = MouthBlur.Observations(target)
        XCTAssertTrue(gap.record(frame: TimeRange(start: start, duration: step), mouths: [box]))
        XCTAssertFalse(gap.record(frame: TimeRange(start: start + step + step, end: target.source.end), mouths: [box]))
        XCTAssertNil(gap.path)
        XCTAssertNil(MouthBlur.lips(face: .zero, points: []))
    }

    func testLockedPictureRollsBackCensorAndMissingPictureCannotBeAnalysed() throws {
        var (p, word) = try fixture()
        let sound = try XCTUnwrap(p.clip(word.clipID))
        let spoken = TranscriptWord(text: word.text, start: sound.sourceTime(at: word.start), duration: word.range.duration)
        let files = [word.mediaID: Transcript(mediaID: word.mediaID, locale: "en", words: [spoken])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: [word.text])
        let target = try XCTUnwrap(MouthBlur(project: p, word: word))
        let frame = target.nominalFrame
        var observations = MouthBlur.Observations(target)
        let box = try mouth(frame: 0)
        var cursor = target.source.start
        while cursor < target.source.end {
            XCTAssertTrue(observations.record(frame: TimeRange(start: cursor, duration: frame), mouths: [box]))
            cursor += frame
        }
        let path = try XCTUnwrap(observations.path)
        let index = try XCTUnwrap(p.locate(target.clipID)).track
        p.tracks[index].locked = true
        var history = History(p)
        XCTAssertThrowsError(try history.perform("Auto censor") { next in
            try next.autoCensor(files, choices: [word.id: .mute], cleanup: cleanup, pitch: 800, level: 0.3)
            XCTAssertEqual(next.clip(word.clipID)?.censors?.first?.sound, .mute)
            try target.apply(path, to: &next)
        }) { error in XCTAssertEqual(error as? EditError, .trackLocked) }
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.canUndo)
        p.tracks[index].locked = false
        p.tracks[index].hidden = true
        XCTAssertNil(MouthBlur(project: p, word: word))
        p.tracks[index].hidden = false
        p.tracks[index].clips[0].isEnabled = false
        XCTAssertNil(MouthBlur(project: p, word: word))
        p.tracks[index].clips[0].isEnabled = true
        p.tracks[index].clips[0].freeze = true
        XCTAssertNil(MouthBlur(project: p, word: word))
    }
}
