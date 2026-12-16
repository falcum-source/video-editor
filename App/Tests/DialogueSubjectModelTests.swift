import Combine
import EditorCore
import Foundation
import XCTest
@testable import Editor

/// Exercise the real editor and playhead frame without requiring a particular
/// device's Vision model to recognise or follow a synthetic subject.
final class DialogueSubjectModelTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let head = PictureBox(centerX: -0.15, centerY: 0, width: 0.16, height: 0.2)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    @MainActor
    private func session() async throws -> (EditorModel, UUID, URL) {
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Follow", settings: ProjectSettings(width: 1280, height: 720, frameRate: .fps30))
        let url = store.mediaFolder(project.id).appendingPathComponent("shot.mov")
        try await SampleMedia.makeVideo(at: url, width: 320, height: 180, seconds: 1, color: SampleMedia.demoBlue)
        let item = MediaItem(name: "Shot", kind: .video, fileName: url.lastPathComponent,
                             duration: Time(seconds: 1), width: 320, height: 180, frameRate: .fps30)
        project.media = [item]
        var clip = Clip(mediaID: item.id, start: .zero, duration: item.duration, sourceStart: Time(seconds: 0.5))
        clip.freeze = true
        project.tracks[0].clips = [clip]
        let half = Time(seconds: 0.5)
        let lines = [0, 1].map { voice -> TimedCaption in
            let range = TimeRange(start: voice == 0 ? .zero : half, duration: half)
            let text = voice == 0 ? "Go" : "Wait"
            return TimedCaption(text: text, range: range, words: Project.wordsByLength(text, over: range, speaker: voice))
        }
        let style = GameDialogue.preset.style
        let id = try project.addCaptions(timed: lines, style: style)
        GameDialogue.finish(in: &project, trackID: id, style: style)
        let first = try XCTUnwrap(project.track(id)?.clips.first)
        try project.setKeyframe(.x, of: first.id, at: first.start, value: 0.04)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        await model.fillMediaDetails()
        await model.fillAudioStreams()
        await model.open()
        return (model, id, url)
    }

    @MainActor
    func testApprovalCancellationRetryUndoAndRedo() async throws {
        let (model, id, _) = try await session()
        defer { model.close() }
        let original = model.project
        let shot = try await model.dialogueSubject(trackID: id, speaker: 0)
        XCTAssertEqual(shot.count, 1)
        XCTAssertEqual(shot.replacing, 1)
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: false)
            XCTFail("Replacing a saved position requires approval")
        } catch DialogueSubjectPlan.Failure.protected {}

        // Cancel at the start signal before the worker has been attached.
        // No sleep or race against media decoding is necessary.
        let watcher = model.analysis.$clipID.compactMap { $0 }.prefix(1).sink { _ in model.cancelAnalysis() }
        defer { watcher.cancel() }
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: true)
            XCTFail("A cancelled pick must not create an edit")
        } catch is CancellationError {}
        XCTAssertFalse(model.analysis.isRunning)
        XCTAssertFalse(model.canUndo)
        XCTAssertEqual(model.project, original)

        let followed = try await model.followDialogueSubject(shot, region: head, replacing: true)
        XCTAssertEqual(followed, 1)
        XCTAssertFalse(model.analysis.isRunning)
        XCTAssertEqual(model.undoName, "Follow speaker")
        let applied = model.project
        let after = try XCTUnwrap(applied.track(id))
        let before = try XCTUnwrap(original.track(id))
        XCTAssertEqual(after.clips.last, before.clips.last)
        XCTAssertEqual(after.clips.first?.title, before.clips.first?.title)
        XCTAssertEqual(try XCTUnwrap(after.clips.first?.keyframes.x.first).value, head.centerX, accuracy: 0.001)
        XCTAssertLessThan(try XCTUnwrap(after.clips.first?.keyframes.y.first).value, -head.height / 2)
        model.undo()
        XCTAssertEqual(model.project, original)
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertEqual(model.project, applied)
    }

    @MainActor
    func testBusyOrStalePicksDoNotDisturbOtherWork() async throws {
        let (model, id, url) = try await session()
        defer { model.close() }
        model.beginDrag()
        do {
            _ = try await model.dialogueSubject(trackID: id, speaker: 0)
            XCTFail("Cannot pick during a drag")
        } catch DialogueSubjectPlan.Failure.busy {}
        model.cancelDrag()
        let shot = try await model.dialogueSubject(trackID: id, speaker: 0)
        XCTAssertTrue(model.analysis.begin(.faces, clipID: shot.pick.clip.id))
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: true)
            XCTFail("A second analysis must not replace the first")
        } catch DialogueSubjectPlan.Failure.busy {}
        XCTAssertEqual(model.analysis.kind, .faces)
        model.analysis.end()

        XCTAssertTrue(model.captionProgress.begin())
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: true)
            XCTFail("Do not track while generating the captions")
        } catch DialogueSubjectPlan.Failure.busy {}
        XCTAssertTrue(model.captionProgress.isRunning)
        model.captionProgress.end()

        // Change an unrelated field after the initial guards but before
        // placement. Publishing the whole prepared project would lose it.
        var changed = model.project
        changed.name = "Revised"
        let watcher = model.analysis.$clipID.compactMap { $0 }.prefix(1).sink { _ in
            XCTAssertTrue(model.edit("Rename") { $0.name = "Revised" })
        }
        defer { watcher.cancel() }
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: true)
            XCTFail("A timeline edit during tracking must prevent publication")
        } catch DialogueSubjectPlan.Failure.stale {}
        XCTAssertEqual(model.project, changed)
        XCTAssertFalse(model.analysis.isRunning)
        do {
            _ = try await model.followDialogueSubject(shot, region: head, replacing: true)
            XCTFail("The old snapshot would reverse the rename")
        } catch DialogueSubjectPlan.Failure.stale {}
        XCTAssertEqual(model.project, changed)
        model.undo()
        let restored = model.project
        let fresh = try await model.dialogueSubject(trackID: id, speaker: 0)
        try Data([0]).write(to: url, options: .atomic)
        do {
            _ = try await model.followDialogueSubject(fresh, region: head, replacing: true)
            XCTFail("A freeze still depends on the recording that was picked")
        } catch DialogueTracking.Failure.changed {}
        XCTAssertFalse(model.analysis.isRunning)
        XCTAssertEqual(model.project, restored)
        XCTAssertFalse(model.canUndo)
    }
}
