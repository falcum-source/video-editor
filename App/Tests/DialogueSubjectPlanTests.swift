import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialogueSubjectPlanTests: XCTestCase {
    private let box = PictureBox(centerX: -0.25, centerY: 0.02, width: 0.16, height: 0.22)

    private func sample(_ voices: [Int] = [0, 0, 0]) throws -> (Project, UUID) {
        var p = Project(name: "Conversation", settings: ProjectSettings(frameRate: .fps60))
        let item = MediaItem(name: "Two people", kind: .video, fileName: "scene.mov", duration: Time(seconds: 90),
                             width: p.settings.width, height: p.settings.height, frameRate: .fps30)
        p.media = [item]
        p.tracks[0].clips = [Clip(mediaID: item.id, start: .zero, duration: item.duration)]
        let cues = voices.enumerated().map { index, voice in
            let range = TimeRange(start: Time(seconds: Double(index)), duration: Time(seconds: 1))
            return TimedCaption(text: "Over here", range: range,
                                words: Project.wordsByLength("Over here", over: range, speaker: voice))
        }
        let id = try p.addCaptions(timed: cues, style: GameDialogue.preset.style)
        GameDialogue.finish(in: &p, trackID: id, style: GameDialogue.preset.style)
        return (p, id)
    }

    func testOneSpeakerOneShotOneUndo() throws {
        var (p, id) = try sample([0, 1, 0, 0, 1])
        let split = Time(seconds: 3)
        let next = Clip(mediaID: p.media[0].id, start: split, duration: Time(seconds: 4))
        p.tracks[0].clips = [Clip(mediaID: p.media[0].id, start: .zero, duration: split), next]
        let scope = try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: Time(seconds: 1.99))
        XCTAssertEqual(scope.shot, p.tracks[0].clips.first)
        XCTAssertEqual(scope.time, FrameRate.fps60.time(ofFrame: 119))
        XCTAssertEqual(scope.count, 2)
        XCTAssertEqual(scope.replacing, 0)
        XCTAssertEqual(Set(scope.plan.probes.map(\.caption)), [0, 2])
        let result = try scope.apply(scope.plan.probes.map { _ in box }, replacing: false)
        XCTAssertEqual(result.count, 2)
        let before = try XCTUnwrap(p.track(id)).clips
        let after = try XCTUnwrap(result.project.track(id)).clips
        for i in [0, 2] {
            XCTAssertFalse(after[i].keyframes.x.isEmpty)
            XCTAssertFalse(after[i].keyframes.y.isEmpty)
            var original = after[i]
            original.keyframes.x = before[i].keyframes.x
            original.keyframes.y = before[i].keyframes.y
            XCTAssertEqual(original, before[i])
        }
        for i in [1, 3, 4] { XCTAssertEqual(after[i], before[i]) }
        var history = History(p)
        history.perform("Follow speaker") { $0 = result.project }
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.project, result.project)
    }

    func testLostSubjectLeavesAdjacentHandEditedCaptionIntactEvenWithConsent() throws {
        var (p, id) = try sample()
        let second = try XCTUnwrap(p.track(id)).clips[1]
        try p.setKeyframe(.x, of: second.id, at: second.start, value: -0.05)
        try p.setKeyframe(.y, of: second.id, at: second.start, value: 0.14)
        let request = try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: .zero)
        XCTAssertEqual(request.replacing, 1)
        let first = request.plan.probes.map { $0.caption == 0 ? box : nil }
        XCTAssertThrowsError(try request.apply(first, replacing: false)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .protected)
        }
        let result = try request.apply(first, replacing: true)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.project.clip(second.id), p.clip(second.id))
        let nothing = request.plan.probes.map { _ -> PictureBox? in nil }
        XCTAssertThrowsError(try request.apply(nothing, replacing: true)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .lost)
        }
        XCTAssertThrowsError(try request.apply([], replacing: true)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .stale)
        }
        let all = try request.apply(request.plan.probes.map { _ in box }, replacing: true)
        XCTAssertEqual(all.count, 3)
        XCTAssertNotEqual(all.project.clip(second.id)?.keyframes.x, p.clip(second.id)?.keyframes.x)
        let repeated = try DialogueSubjectPlan(project: all.project, path: [], trackID: id, speaker: 0, at: .zero)
        XCTAssertThrowsError(try repeated.apply(repeated.plan.probes.map { _ in box }, replacing: true)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .same)
        }
    }

    func testSingleFrameOverlayExcludesTheEntireCueAndNeverChoosesAnAmbiguousFrame() throws {
        var (p, id) = try sample()
        let start = Time(seconds: 1.6)
        let insert = Clip(mediaID: p.media[0].id, start: start, duration: FrameRate.fps60.time(ofFrame: 1))
        p.tracks.append(Track(kind: .video, name: "Insert", clips: [insert]))
        let request = try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: .zero)
        XCTAssertEqual(Set(request.plan.probes.map(\.caption)), [0, 2])
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: start)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .shot)
        }
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: p.duration))
    }

    func testMixedSpeechLockedHiddenAndEditedScopesAreNeverOverwritten() throws {
        var (p, id) = try sample()
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[t].clips[0].title?.words[1].speaker = 1
        p.tracks[t].clips[1].isEnabled = false
        let path = [UUID()]
        let request = try DialogueSubjectPlan(project: p, path: path, trackID: id, speaker: 0, at: .zero)
        XCTAssertEqual(Set(request.plan.probes.map(\.caption)), [2])
        XCTAssertTrue(request.isCurrent(p, path: path))
        XCTAssertFalse(request.isCurrent(p, path: []))
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: path, trackID: id, speaker: 1, at: .zero))
        p.tracks[t].locked = true
        XCTAssertFalse(request.isCurrent(p, path: path))
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: path, trackID: id, speaker: 0, at: .zero))
        p.tracks[t].locked = false
        p.tracks[t].hidden = true
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: path, trackID: id, speaker: 0, at: .zero))
    }

    func testTooMuchSpeechDoesNotReturnAPartialShot() throws {
        let (p, id) = try sample(Array(repeating: 0, count: 60))
        XCTAssertThrowsError(try DialogueSubjectPlan(project: p, path: [], trackID: id, speaker: 0, at: .zero)) {
            XCTAssertEqual($0 as? DialogueSubjectPlan.Failure, .excessive)
        }
    }
}
