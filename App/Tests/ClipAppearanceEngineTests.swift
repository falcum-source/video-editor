import EditorCore
import XCTest
@testable import Editor

final class ClipAppearanceEngineTests: XCTestCase {
    @MainActor
    func testShiftETogglesSelectionAndYieldsToPersonalBindings() throws {
        var project = Project(name: "Keys")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "take.mov", duration: Time(seconds: 3),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        var bindings = ShortcutMap()
        XCTAssertEqual(ClipEnableShortcut.key, KeyShortcut("E"))
        model.selection = nil
        XCTAssertFalse(ClipEnableShortcut.perform(in: model, bindings: bindings))
        model.selection = video.id
        XCTAssertTrue(ClipEnableShortcut.perform(in: model, bindings: bindings))
        XCTAssertEqual(model.project.linkedClips(of: video.id).map(\.isEnabled), [false, false])
        try bindings.set(KeyShortcut("E"), for: "edit.razor")
        XCTAssertFalse(ClipEnableShortcut.perform(in: model, bindings: bindings))
        XCTAssertEqual(model.selectedClip?.isEnabled, false)
        bindings.reset("edit.razor")
        XCTAssertTrue(ClipEnableShortcut.perform(in: model, bindings: bindings))
        XCTAssertEqual(model.project, project)
        model.undo()
        XCTAssertEqual(model.selectedClip?.isEnabled, false)
        model.undo()
        XCTAssertEqual(model.project, project)
    }

    @MainActor
    func testOnlyEnableFollowsLinkedMediaAndEachActionUndoesSeparately() throws {
        var project = Project(name: "Interview")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "take.mov", duration: Time(seconds: 3),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let audio = try XCTUnwrap(project.linkedSound(of: video))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        model.selection = video.id
        XCTAssertTrue(model.renameClip(video.id, to: "  Intro  "))
        XCTAssertTrue(model.setClipLabel(video.id, to: .teal))
        XCTAssertEqual(model.project.clip(video.id)?.name, "Intro")
        XCTAssertEqual(model.project.clip(video.id)?.label, .teal)
        XCTAssertEqual(model.project.mediaItem(item.id)?.name, "Camera")
        XCTAssertNil(model.project.clip(audio.id)?.name)
        XCTAssertNil(model.project.clip(audio.id)?.label)
        model.selection = audio.id
        XCTAssertFalse(model.renameClip(video.id, to: "Stale"))
        XCTAssertTrue(model.setClipEnabled(audio.id, to: false))
        XCTAssertEqual(model.project.linkedClips(of: audio.id).map(\.isEnabled), [false, false])
        XCTAssertEqual(model.project.duration, project.duration)
        model.undo()
        XCTAssertEqual(model.project.linkedClips(of: video.id).map(\.isEnabled), [true, true])
        XCTAssertEqual(model.project.clip(video.id)?.label, .teal)
        model.undo()
        XCTAssertNil(model.project.clip(video.id)?.label)
        XCTAssertEqual(model.project.clip(video.id)?.name, "Intro")
        model.undo()
        XCTAssertEqual(model.project, project)
    }
}
