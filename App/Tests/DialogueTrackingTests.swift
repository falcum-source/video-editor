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
        XCTAssertEqual(output.sourceIDs, [p.media[0].id])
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
        XCTAssertTrue(bottom.sourceIDs.isEmpty)
    }

    func testWidthChangesEaseBeforeTheCaptionCutAndNeverCrossAPortraitEdge() throws {
        for (w, h) in [(1920, 1080), (360, 1440)] {
            var (p, id) = try sample(starts: [1, 2, 3])
            p.settings.width = w; p.settings.height = h
            p.media[0].width = w; p.media[0].height = h
            let track = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
            for (i, text) in ["I", "WWWWWWWWWWWWWWWWWWWWWWWW", "OH"].enumerated() {
                var title = GameDialogue.title(for: 1)
                title.text = text
                title.words = [TitleWord(text: text, start: .zero, duration: Time(seconds: 1), speaker: 1)]
                p.tracks[track].clips[i].title = title
            }
            let plan = try Follow.plan(p, trackID: id)
            var edge = face
            edge.centerX = 0.4
            let result = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in edge }) {
                GameDialogue.estimatedWidth(of: $0, in: p.settings)
            }
            XCTAssertEqual(result.followed, 3)
            let cues = result.project.tracks[track].clips
            for cue in cues {
                let width = GameDialogue.estimatedWidth(of: try XCTUnwrap(cue.title), in: p.settings)
                for key in cue.keyframes.x { XCTAssertLessThanOrEqual(abs(key.value) + width / 2, 0.46) }
            }
            for (a, b) in zip(cues, cues.dropFirst()) {
                let last = a.transform(at: a.end - p.settings.frameRate.frame).x
                let first = b.transform(at: b.start).x
                XCTAssertLessThanOrEqual(abs(last - first), 0.001, "\(w)×\(h) jumped at \(b.start.seconds)")
            }
        }
    }

    func testStaticPositionMatchesAttachmentAndDoesNotFillGraphWithIdleKeys() throws {
        let (p, id) = try sample(starts: [1, 4], duration: 2)
        let plan = try Follow.plan(p, trackID: id)
        let result = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in face }) { _ in 0.2 }
        var attached = p
        let clip = p.tracks[0].clips[0]
        for (i, cue) in p.tracks[plan.track].clips.enumerated() {
            let path = TrackedPath(plan.probes.filter { $0.caption == i }.compactMap { probe in
                probe.source.map { TrackSample(time: $0, box: face) }
            })
            let tracked = try XCTUnwrap(result.project.clip(cue.id))
            attached.tracks[plan.track].clips[i].transform = tracked.transform(at: cue.start)
            try attached.attach(cue.id, to: path, of: clip.id, anchor: cue.start)
            let native = try XCTUnwrap(attached.clip(cue.id))
            XCTAssertEqual(tracked.keyframes.x.count, native.keyframes.x.count)
            XCTAssertEqual(tracked.keyframes.y.count, native.keyframes.y.count)
            XCTAssertEqual(tracked.transform(at: cue.end).x, native.transform(at: cue.end).x, accuracy: 0.0001)
            XCTAssertEqual(tracked.transform(at: cue.end).y, native.transform(at: cue.end).y, accuracy: 0.0001)
        }
    }

    func testMovingHeadAttachmentPreservesHeadroomUnderRotationAndRetime() throws {
        var (project, id) = try sample(duration: 2, rate: .ntsc30)
        project.tracks[0].clips[0].transform.rotation = 18
        project.tracks[0].clips[0].transform.scale = 1.15
        project.tracks[0].clips[0].speed = 2
        project.tracks[0].clips[0].reversed = true
        let plan = try Follow.plan(project, trackID: id)
        let heads = plan.probes.indices.map { index in
            PictureBox(centerX: -0.07 + Double(index) * 0.01, centerY: 0.1, width: 0.09, height: 0.15)
        }
        let result = try Follow.apply(plan, to: project, observations: heads) { _ in 0.25 }
        let cue = try XCTUnwrap(result.project.track(id)?.clips.first)
        XCTAssertEqual(cue.transform.y, 0.30)
        XCTAssertEqual(cue.transform.x, 0)
        XCTAssertEqual(result.followed, 1)
        let mapped = try plan.probes.indices.map { i in
            try XCTUnwrap(Follow.point(heads[i], probe: plan.probes[i], project: project))
        }
        for i in mapped.indices {
            let prev = mapped[max(0, i - 1)], next = mapped[min(i + 1, mapped.count - 1)]
            let weight = i == 0 || i + 1 == mapped.count ? 3.0 : 4.0
            let target = cue.transform(at: plan.probes[i].time)
            let expectedX = (prev.x + next.x + (weight - 2) * mapped[i].x) / weight
            let expectedY = (prev.y + next.y + (weight - 2) * mapped[i].y) / weight
            XCTAssertEqual(target.x, expectedX, accuracy: 0.0005)
            XCTAssertEqual(target.y, expectedY, accuracy: 0.0005)
        }
    }

    func testTwoFrameShotCannotBorrowConfirmationFromADifferentVoice() throws {
        var (p, id) = try sample(starts: [1, 2])
        let track = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[track].clips[1].title?.words[0].speaker = 0
        p.tracks[track].clips[1].title?.words[1].speaker = 0
        let plan = try Follow.plan(p, trackID: id)
        let heads = plan.probes.map { probe in
            probe.time == Time(seconds: 2) || probe.time == Time(seconds: 2) - p.settings.frameRate.frame ? face : nil
        }
        let result = try Follow.apply(plan, to: p, observations: heads) { _ in 0.2 }
        XCTAssertEqual(result.project, p)
    }

    func testSubpixelNoiseCannotMoveDialogueOnA240pPicture() throws {
        var (p, id) = try sample()
        p.media[0].width = 320; p.media[0].height = 240
        let plan = try Follow.plan(p, trackID: id)
        let speck = PictureBox(centerX: 0.1, centerY: 0.1, width: 4.0 / 320, height: 5.0 / 240)
        let tiny = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in speck }) { _ in 0.25 }
        XCTAssertEqual(tiny.followed, 0)
        let small = PictureBox(centerX: 0.1, centerY: 0.1, width: 12.0 / 320, height: 16.0 / 240)
        let clear = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in small }) { _ in 0.25 }
        XCTAssertEqual(clear.followed, 1)
    }

    func testPartialOverlayStaysHomeUntilItsLastDisplayedFrame() throws {
        var (p, id) = try sample(starts: [0], duration: 3)
        let overlay = Clip(mediaID: p.media[0].id, start: Time(seconds: 1), duration: Time(seconds: 1))
        p.tracks.append(Track(kind: .video, name: "V2", clips: [overlay]))
        let plan = try Follow.plan(p, trackID: id)
        let result = try Follow.apply(plan, to: p, observations: plan.probes.map { _ in face }) { _ in 0.2 }
        let cue = try XCTUnwrap(result.project.track(id)?.clips.first)
        for frame in 30..<60 {
            let pose = cue.transform(at: Time(seconds: Double(frame) / 30))
            XCTAssertEqual(pose.x, 0)
            XCTAssertEqual(pose.y, 0.30)
        }
        XCTAssertEqual(cue.transform(at: overlay.end).x, face.centerX, accuracy: 0.001)
    }

    func testManualTrackingCannotBorrowAHeadAtStartOfPartlyTrackedLine() throws {
        let (p, id) = try sample(starts: [1, 2])
        let plan = try Follow.plan(p, trackID: id)
        let seen = plan.probes.map { $0.time == Time(seconds: 2) ? nil : face }
        let output = try Follow.apply(plan, to: p, observations: seen, carryAfterLoss: false) { _ in 0.25 }
        let cue = try XCTUnwrap(output.project.track(id)?.clips.last)
        XCTAssertEqual(output.followed, 2)
        XCTAssertEqual(cue.transform(at: cue.start).y, 0.30)
        XCTAssertEqual(cue.transform(at: cue.end).x, face.centerX, accuracy: 0.001)
    }

    func testDetectorBlinkNeedsSameSubjectOnBothSidesAndNeverBridgesACrossing() throws {
        let (p, id) = try sample()
        let plan = try Follow.plan(p, trackID: id)
        let mid = plan.probes.count / 2
        var input = plan.probes.map { _ in Follow.Detection.head(face) }
        input[mid] = .empty
        let repaired = Follow.heads(input, plan: plan)
        XCTAssertTrue(repaired.allSatisfy { $0 == face })
        let output = try Follow.apply(plan, to: p, observations: repaired) { _ in 0.25 }
        let cue = try XCTUnwrap(output.project.track(id)?.clips.first)
        XCTAssertTrue(cue.keyframes.y.allSatisfy { $0.value < 0 })
        input[mid] = .blocked
        XCTAssertTrue(Follow.heads(input, plan: plan)[mid...].allSatisfy { $0 == nil })
        var other = face
        other.centerX = 0.22
        for i in mid..<input.count { input[i] = .head(other) }
        XCTAssertTrue(Follow.heads(input, plan: plan)[mid...].allSatisfy { $0 == nil })
        input[mid] = .empty
        XCTAssertTrue(Follow.heads(input, plan: plan)[mid...].allSatisfy { $0 == nil })
    }

    func testSavedPathUsesOnlyReliableSameSpeakerSamplesOnSequenceClock() throws {
        var (p, id) = try sample()
        p.tracks[0].clips[0].reversed = true
        let plan = try Follow.plan(p, trackID: id)
        let cue = try XCTUnwrap(p.track(id)?.clips.first)
        let probes = plan.probes
        let probe = probes[2]
        let step = Time(seconds: 0.1)
        let a = TrackSample(time: probe.time - step, box: face)
        var b = TrackSample(time: probe.time + step, box: face)
        b.box.centerX += 0.04
        let path = TrackedPath([a, b])
        var style = CaptionStyle(speakerStyles: [CaptionSpeakerStyle(speaker: 1, followPath: path)], followSpeaker: true)
        XCTAssertEqual(Follow.suppliedPath(for: cue, style: style), path)
        XCTAssertNotEqual(probe.source, probe.time)
        XCTAssertEqual(try XCTUnwrap(Follow.suppliedHead(path, at: probe)).centerX, -0.18, accuracy: 0.001)
        XCTAssertNil(Follow.suppliedHead(path, at: probes[0]))
        XCTAssertNil(Follow.suppliedHead(path, at: try XCTUnwrap(probes.last)))
        b.confidence = 0.1
        XCTAssertNil(Follow.suppliedHead(TrackedPath([a, b]), at: probe))
        b.confidence = 1
        b.time = probe.time + Time(seconds: 1)
        XCTAssertNil(Follow.suppliedHead(TrackedPath([a, b]), at: probe))
        let next = probes[3]
        let hidden = TrackedPath([TrackSample(time: probe.time, box: face),
                                  TrackSample(time: probe.time + Time(seconds: 0.03), box: face, confidence: 0),
                                  TrackSample(time: next.time, box: face)])
        XCTAssertNil(Follow.suppliedHead(hidden, at: probe, next: next))
        XCTAssertNil(Follow.suppliedHead(hidden, at: next, previous: probe))
        style.followSpeaker = false
        XCTAssertNil(Follow.suppliedPath(for: cue, style: style))
        style.followSpeaker = true
        style.speakerStyles[0].speaker = 0
        XCTAssertNil(Follow.suppliedPath(for: cue, style: style))
        p.tracks[plan.track].clips[0].title?.words[0].speaker = nil
        XCTAssertTrue(try Follow.plan(p, trackID: id).probes.isEmpty)
    }
}
