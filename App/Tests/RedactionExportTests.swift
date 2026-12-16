import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class RedactionExportTests: XCTestCase {
    @MainActor
    func testSilentAndMutedExportsVerifyMaskedVideoWithoutRequiringHiddenPictures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Masked interview")
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        let file = root.appendingPathComponent("shot.mov")
        try await SampleMedia.makeVideo(at: file, width: 160, height: 90, seconds: 1, color: SampleMedia.demoRed)
        let item = try await model.library.importFile(at: file)
        project.media = [item]
        let lane = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        let clip = try project.insert(media: item.id, inTrack: project.tracks[lane].id, at: .zero)
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        project.tracks[lane].clips[0].masks = [mask]
        project.tracks[lane].clips[0].muted = true
        XCTAssertThrowsError(try model.validateExportSources(project, range: clip.range, video: true, audio: true))
        try store.recordingReviews(project.id).rememberNew(
            [.init(item, .picture): try XCTUnwrap(model.library.entry(item.id)?.fileIdentity)], in: model.library.folder)
        let mixed = try model.validateExportSources(project, range: clip.range, video: true, audio: true)
        XCTAssertTrue(mixed.inputs.isEmpty)
        XCTAssertNotNil(mixed.pictureOnly)
        let sound = try model.validateExportSources(project, range: clip.range, video: false, audio: true)
        XCTAssertNil(sound.pictureOnly)
        let silent = try model.validateExportSources(project, range: clip.range, video: true, audio: false)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: nil, exportAudio: silent))
        var settings = ExportSettings()
        settings.audio = .none
        let output = root.appendingPathComponent("silent.mp4")
        let request = ExportFormats.request(built, try settings.resolved(for: project), to: output)
        let checks = try XCTUnwrap(request.audioSources)
        XCTAssertTrue(checks.inputs.isEmpty)
        try await checks.verify()

        project.tracks[lane].hidden = true
        let hidden = try model.validateExportSources(project, range: clip.range, video: true, audio: false)
        XCTAssertNil(hidden.pictureOnly)
        let url = model.library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        try await hidden.verify()
        try await sound.verify()
        do {
            try await ExportRenderer(request).run()
            XCTFail("Published a replacement picture using stale masks")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("tracked masks"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
        for sources in [mixed, checks] {
            do {
                try await sources.verify()
                XCTFail("Accepted old mask coordinates on a replacement recording")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("tracked masks"))
            }
        }
    }
}

extension RedactionExportTests {
    @MainActor
    func testOnlyTheWindowReviewingTheCurrentMovieCanConfirmTrackedMasks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Mask review")
        let file = root.appendingPathComponent("shot.mov")
        try await SampleMedia.makeVideo(at: file, width: 160, height: 90, seconds: 1, color: SampleMedia.demoRed)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: file)
        project.media = [item]
        let lane = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        let clip = try project.insert(media: item.id, inTrack: project.tracks[lane].id, at: .zero)
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        project.tracks[lane].clips[0].masks = [mask]
        try store.save(project)

        let first = EditorModel(project: project, store: store)
        defer { first.close(); first.release() }
        await first.open()
        let audioOnly = await first.pendingRecordingReviews(.init(video: false))
        XCTAssertTrue(audioOnly.isEmpty)
        let pictureOnly = await first.pendingRecordingReviews(.init(audio: false))
        XCTAssertEqual(pictureOnly.count, 1)
        let prompt = try XCTUnwrap(pictureOnly.first)
        let original = library.url(item)
        try Data(contentsOf: file).write(to: original, options: .atomic)
        do {
            try await first.confirmRecording(prompt)
            XCTFail("Stale approval accepted")
        } catch is ExportError {}
        let second = EditorModel(project: try store.open(project.id), store: store)
        defer { second.close(); second.release() }
        await second.open()
        let pending = await second.pendingRecordingReviews()
        let checked = try XCTUnwrap(pending.first)
        XCTAssertThrowsError(try second.validateExportSources(project, range: clip.range, video: true, audio: false))
        try await second.confirmRecording(checked)
        let current = await second.pendingRecordingReviews()
        XCTAssertTrue(current.isEmpty)
        do {
            try await first.confirmRecording(prompt)
            XCTFail("Stale approval accepted")
        } catch is ExportError {}
        XCTAssertNoThrow(try second.validateExportSources(project, range: clip.range, video: true, audio: false))
        let duplicate = try store.duplicate(project.id)
        let copied = try store.open(duplicate.id)
        let disk = ProjectStore(root: store.root)
        let copy = EditorModel(project: copied, store: disk)
        defer { copy.close(); copy.release() }
        await copy.open()
        let copiedChecks = await copy.pendingRecordingReviews()
        XCTAssertTrue(copiedChecks.isEmpty)
        XCTAssertNoThrow(try copy.validateExportSources(copied, range: clip.range, video: true, audio: false))

        try Data(contentsOf: file).write(to: original, options: .atomic)
        let reopened = EditorModel(project: try disk.open(project.id), store: disk)
        defer { reopened.close(); reopened.release() }
        await reopened.open()
        XCTAssertThrowsError(try reopened.validateExportSources(project, range: clip.range, video: true, audio: false))
        let changed = await reopened.pendingRecordingReviews()
        let late = try XCTUnwrap(changed.first)
        var other = project
        other.name = "Changed in another window"
        try store.save(other)
        do {
            try await reopened.confirmRecording(late)
            XCTFail("Confirmed a different edit")
        } catch is ExportError {}
        let final = await copy.pendingRecordingReviews()
        XCTAssertTrue(final.isEmpty)
    }
}
