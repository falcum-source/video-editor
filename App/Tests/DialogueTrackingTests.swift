import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialogueTrackingTests: XCTestCase {
    typealias Follow = DialogueTracking

    private let face = PictureBox(centerX: -0.2, centerY: 0.1, width: 0.1, height: 0.16)

    private func sample(starts: [Double] = [1], duration: Double = 1, rate: FrameRate = .fps30) throws -> (Project, UUID) {
        var project = Project(name: "Dialogue", settings: ProjectSettings(frameRate: rate))
        let item = MediaItem(name: "Picture", kind: .video, fileName: "clip.mov", duration: Time(seconds: 600),
                             width: project.settings.width, height: project.settings.height, frameRate: rate)
        project.media = [item]
        project.tracks[0].clips = [Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 90))]
        let lines = starts.map { time -> TimedCaption in
            let span = TimeRange(start: Time(seconds: time), duration: Time(seconds: duration))
            return TimedCaption(text: "DÉJÀ VU", range: span, words: Project.wordsByLength("DÉJÀ VU", over: span, speaker: 1))
        }
        let id = try project.addCaptions(timed: lines, style: CaptionStyle(verticalPosition: 0.30))
        return (project, id)
    }

    func testNeverPicksOneOfSeveralPeopleOrInfersAVoiceFromAPicture() {
        let body = PictureBox(centerX: -0.2, centerY: 0.17, width: 0.3, height: 0.45)
        var other = body
        other.centerX = 0.25
        XCTAssertEqual(Follow.subject(faces: [face], people: [body]), face)
        XCTAssertNotNil(Follow.subject(faces: [], people: [body]))
        XCTAssertNil(Follow.subject(faces: [face, face], people: []))
        XCTAssertNil(Follow.subject(faces: [face], people: [body, other]))
        XCTAssertNil(Follow.subject(faces: [face], people: [other]))
        XCTAssertNil(Follow.subject(faces: [], people: []))
    }

    func testFollowEasesHomeAndPreservesWordsOnTheCaptionClock() throws {
        let (p, id) = try sample()
        let plan = try Follow.plan(p, trackID: id)
        let seen = plan.probes.indices.map { i -> PictureBox? in
            guard (2...4).contains(i) else { return nil }
            var box = face
            if i == 3 { box.centerX += 0.04 }
            return box
        }
        let output = try Follow.apply(plan, to: p, observations: seen) { _ in 0.25 }
        XCTAssertEqual(output.followed, 1)
        let cue = try XCTUnwrap(output.project.track(id)?.clips.first)
        XCTAssertEqual(cue.title, p.track(id)?.clips.first?.title)
        XCTAssertEqual(cue.title?.words.first?.speaker, 1)
        XCTAssertEqual(cue.keyframes.y.first?.time, .zero)
        XCTAssertEqual(cue.keyframes.y.first?.value, 0.30)
        XCTAssertEqual(cue.keyframes.y.last?.value, 0.30)
        XCTAssertEqual(cue.keyframes.y.map(\.easing).filter { $0 == .easeInOut }.count, 2)
        guard cue.keyframes.x.count > 3 else { return XCTFail("No tracking keys") }
        XCTAssertEqual(cue.keyframes.x[3].value, -0.18, accuracy: 0.0001)
        XCTAssertLessThan(cue.keyframes.y[3].value, face.centerY - face.height / 2)
        XCTAssertTrue(output.project.problems().isEmpty)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(output.project)), output.project)
    }

    func testStaysInFrameAfterRotationCropAndReversedRetime() throws {
        var (p, id) = try sample(rate: .ntsc30)
        var clip = p.tracks[0].clips[0]
        clip.speed = 2
        clip.reversed = true
        clip.transform.rotation = 90
        p.tracks[0].clips[0] = clip
        let plan = try Follow.plan(p, trackID: id)
        let probe = try XCTUnwrap(plan.probes.first)
        XCTAssertEqual(probe.source, clip.sourceTime(at: probe.time) - Time(flicks: 1))
        let head = PictureBox(centerX: -0.03, centerY: 0.2, width: 0.06, height: 0.1)
        let anchor = try XCTUnwrap(Follow.point(head, probe: probe, project: p))
        let center = p.framePoint(of: clip, pictureX: head.centerX, pictureY: head.centerY, at: probe.time)
        XCTAssertEqual(anchor.x, center.x, accuracy: 0.0001)
        XCTAssertLessThan(anchor.y, center.y)
        let tracked = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in head }) { _ in 0.88 }
        XCTAssertEqual(tracked.followed, 1)
        XCTAssertEqual(tracked.project.track(id)?.clips.first?.keyframes.x.first?.value, 0)
        var crop = Effect(kind: .crop)
        crop.parameters["bottom"] = Animatable(value: 0.40)
        clip.effects = [crop]
        let cropped = Follow.Probe(caption: 0, time: probe.time, target: clip)
        XCTAssertNil(Follow.point(head, probe: cropped, project: p))
        clip.transform.scale = 12
        clip.effects = []
        let offscreen = Follow.Probe(caption: 0, time: probe.time, target: clip)
        XCTAssertNil(Follow.point(head, probe: offscreen, project: p))
    }

    func testOnlySamplesSpeechAndNeverBridgesShotsOrOverwritesManualPosition() throws {
        var (p, id) = try sample(starts: [1, 50], duration: 0.5)
        let plan = try Follow.plan(p, trackID: id)
        XCTAssertFalse(plan.limited)
        XCTAssertLessThanOrEqual(plan.probes.count, 10)
        for probe in plan.probes {
            let clip = p.tracks[plan.track].clips[probe.caption]
            XCTAssertTrue(clip.range.contains(probe.time))
            XCTAssertEqual(p.settings.frameRate.snap(probe.time), probe.time)
        }
        let limited = try Follow.plan(p, trackID: id, limit: 5)
        XCTAssertTrue(limited.limited)
        XCTAssertTrue(limited.probes.allSatisfy { $0.caption == 0 })
        p.tracks[plan.track].clips[1].keyframes.x = [Keyframe(time: .zero, value: -0.2)]
        _ = try p.split(p.tracks[0].clips[0].id, at: Time(seconds: 1.2))
        let cut = try Follow.plan(p, trackID: id)
        XCTAssertTrue(cut.probes.allSatisfy { $0.caption == 0 })
        let seen = cut.probes.map { probe in
            probe.time == Time(seconds: 1.2) || probe.time == Time(seconds: 1.2) - p.settings.frameRate.frame ? face : nil
        }
        let result = try Follow.apply(cut, to: p, observations: seen) { _ in 0.25 }
        XCTAssertEqual(result.followed, 0)
        XCTAssertEqual(result.project, p)
        p.tracks[0].hidden = true
        let blank = try Follow.plan(p, trackID: id)
        XCTAssertTrue(blank.probes.allSatisfy { $0.target == nil })
    }

    func testSpeedRampTakesOnlyDisplayedFramesAndNeverInterpolatesAcrossACameraCut() throws {
        var (p, id) = try sample()
        let clip = try p.setSpeedRamp(p.tracks[0].clips[0].id, [
            SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: Time(seconds: 3), speed: 2)
        ])
        let plan = try Follow.plan(p, trackID: id)
        let heads = plan.probes.map { probe -> PictureBox in
            XCTAssertEqual(probe.source, clip.sourceTime(at: probe.time))
            var box = face
            if probe.time >= Time(seconds: 1.5) { box.centerX = 0.23 }
            return box
        }
        let result = try Follow.apply(plan, to: p, observations: heads) { _ in 0.2 }
        XCTAssertEqual(result.followed, 1)
        let title = try XCTUnwrap(result.project.track(id)?.clips.first)
        XCTAssertEqual(title.keyframes.x.filter { $0.easing == .hold }.count, 1)
        XCTAssertTrue(title.keyframes.x.allSatisfy { abs($0.value) > 0.18 })
    }

    func testDenseCaptionsBoundedAndOtherVisiblePicturesStayAtHome() throws {
        var (p, id) = try sample(starts: (0..<200).map { Double($0) * 0.4 }, duration: 0.4)
        let plan = try Follow.plan(p, trackID: id)
        XCTAssertTrue(plan.limited)
        XCTAssertLessThanOrEqual(plan.probes.count, 360)
        let observations = plan.probes.map { _ in face }
        let output = try Follow.apply(plan, to: p, observations: observations) { _ in 0.4 }
        XCTAssertGreaterThan(output.followed, 0)
        XCTAssertEqual(output.project.track(id)?.clips.last, p.track(id)?.clips.last)
        let video = p.tracks[0].clips[0]
        let other = Clip(mediaID: video.mediaID, start: .zero, duration: video.duration)
        p.tracks.append(Track(kind: .video, name: "V2", clips: [other]))
        let ambiguous = try Follow.plan(p, trackID: id)
        XCTAssertTrue(ambiguous.probes.allSatisfy { $0.target == nil })
        let bottom = try Follow.apply(ambiguous, to: p, observations: observations) { _ in 0.4 }
        XCTAssertEqual(bottom.project, p)
    }
}
