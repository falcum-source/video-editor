import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// No microphone or interactive system prompts. The file is the same mono
/// AAC container as the recorder's output, generated from a synthetic tone.
final class VoiceOverCaptureTests: XCTestCase {
    func testRouteChangesOnlyIgnoreNotificationsThatKeepTheSameInput() {
        XCTAssertFalse(VoiceOverRecorder.shouldStop(.categoryChange, input: "builtIn", current: "builtIn", canRecord: true))
        XCTAssertFalse(VoiceOverRecorder.shouldStop(.routeConfigurationChange, input: "hfp", current: "hfp", canRecord: true))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.routeConfigurationChange, input: "hfp", current: "builtIn", canRecord: true))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.override, input: "builtIn", current: nil, canRecord: true))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.categoryChange, input: "hfp", current: "hfp", canRecord: false))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.oldDeviceUnavailable, input: nil, current: nil, canRecord: true))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.newDeviceAvailable, input: nil, current: nil, canRecord: true))
        XCTAssertTrue(VoiceOverRecorder.shouldStop(.noSuitableRouteForCategory, input: nil, current: nil, canRecord: true))
    }

    @MainActor
    func testStoppedTakeKeepsPhysicalStreamAndSurvivesUndoAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let p = try store.create(name: "Voice")
        let model = EditorModel(project: p, store: store)
        defer { model.release() }
        let id = UUID()
        let folder = model.library.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(id.uuidString + ".m4a")
        let destination = VoiceOverPlacement(start: Time(seconds: 1), sequence: nil)
        try SampleMedia.makeTone(at: url, seconds: 0.8)
        model.voiceOverRecovery.began(id)
        model.voiceOverRecovery.stopped(id)
        await model.placeVoiceOver(url, at: destination)
        let saved = try store.open(p.id)
        let media = try XCTUnwrap(saved.mediaItem(id))
        XCTAssertEqual(media.name, "Voice-over 1")
        let stream = try XCTUnwrap(media.audioStreams?.first)
        XCTAssertEqual(stream.index, 0)
        XCTAssertEqual(stream.channels, 1)
        let loaded = try XCTUnwrap(model.library.entry(id)?.streams.first)
        XCTAssertEqual(stream.trackID, Int(loaded.trackID))
        XCTAssertEqual(saved.audioTracks.flatMap(\.clips).first?.start, destination.start)
        model.undo()
        XCTAssertNil(model.rootProject.mediaItem(id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        model.redo()
        XCTAssertEqual(model.rootProject.mediaItem(id), media)
        XCTAssertTrue(model.saveNow())
        XCTAssertEqual(try store.open(p.id).mediaItem(id), media)
        // A delayed duplicate stop may never turn one take into two clips.
        await model.placeVoiceOver(url, at: destination)
        XCTAssertEqual(model.rootProject.audioTracks.flatMap(\.clips).count, 1)
    }

    @MainActor
    func testShortTakeAndCancelledPermissionDoNotAddMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let p = try store.create(name: "Short")
        let model = EditorModel(project: p, store: store)
        defer { model.release() }
        model.voiceOverRequest = UUID()
        model.cancelVoiceOver()
        XCTAssertNil(model.voiceOverRequest)
        model.voiceOverRequest = UUID()
        model.close()
        XCTAssertNil(model.voiceOverRequest)
        let id = UUID()
        let url = model.voiceOverRecovery.recording(id)
        try FileManager.default.createDirectory(at: model.library.folder, withIntermediateDirectories: true)
        try SampleMedia.makeTone(at: url, seconds: 0.08)
        model.voiceOverRecovery.began(id)
        model.voiceOverRecovery.stopped(id)
        await model.placeVoiceOver(url, at: VoiceOverPlacement(start: .zero, sequence: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(model.rootProject, p)
    }

    @MainActor
    func testInterruptedTakeRecoveryIsExplicitAndOnlyAddsToBin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let p = try store.create(name: "Recovered")
        let model = EditorModel(project: p, store: store)
        defer { model.release() }
        let id = UUID()
        let url = model.voiceOverRecovery.recording(id)
        try FileManager.default.createDirectory(at: model.library.folder, withIntermediateDirectories: true)
        try SampleMedia.makeTone(at: url, seconds: 0.8)
        model.voiceOverRecovery.began(id)
        model.voiceOverRecovery.stopped(id)
        model.voiceOverRecovery.release(id)
        let pending = await model.unfinishedVoiceOvers()
        let take = try XCTUnwrap(pending.first)
        XCTAssertEqual(take.id, id)
        XCTAssertEqual(model.rootProject, p)
        var rendering = p
        rendering.media = [MediaItem(id: id, name: "Voice-over", kind: .audio, fileName: url.lastPathComponent,
                                     duration: Time(seconds: 0.8), hasAudio: true)]
        store.exportSources.saved(ExportQueue(), rendering: rendering)
        XCTAssertTrue(model.voiceOverInExport(take))
        XCTAssertFalse(model.discardVoiceOver(take))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        store.exportSources.saved(ExportQueue(), rendering: nil)
        XCTAssertFalse(model.voiceOverInExport(take))
        let recovered = await model.recoverVoiceOver(take)
        XCTAssertTrue(recovered)
        XCTAssertEqual(model.rootProject.tracks, p.tracks)
        XCTAssertEqual(try store.open(p.id).mediaItem(id)?.fileName, url.lastPathComponent)
        XCTAssertFalse(model.discardVoiceOver(take))
        let second = await model.recoverVoiceOver(take)
        XCTAssertFalse(second)
        model.undo()
        XCTAssertNil(model.rootProject.mediaItem(id))
        XCTAssertTrue(model.saveNow())
        let afterUndo = await model.unfinishedVoiceOvers()
        XCTAssertTrue(afterUndo.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
