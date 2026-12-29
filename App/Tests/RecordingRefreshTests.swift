import AVFoundation
import Combine
import EditorCore
import XCTest
@testable import Editor

final class RecordingRefreshTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func recording() async throws -> (ProjectStore, Project, MediaItem) {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Voices")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let file = root.appendingPathComponent("voice.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1)
        let item = try await library.importFile(at: file)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        return (store, project, item)
    }

    func testOpeningSeveralRecordingsPreservesOrderAndRejectsAnEarlyReplacement() async throws {
        let (store, project, first) = try await recording()
        let folder = store.mediaFolder(project.id)
        let writer = MediaLibrary(folder: folder)
        var items = [first]
        for index in 1...4 {
            let file = root.appendingPathComponent("source-\(index).m4a")
            try SampleMedia.makeTone(at: file, seconds: 0.25, frequency: Double(220 + index * 100))
            items.append(try await writer.importFile(at: file))
        }
        let library = MediaLibrary(folder: folder)
        await library.open([first])
        let cached = try XCTUnwrap(library.entry(first.id))
        let checks = await library.checkSources(items, restoring: false)
        XCTAssertEqual(checks.map(\.item), items)
        XCTAssertFalse(checks[0].changed)
        for check in checks.dropFirst() {
            XCTAssertTrue(check.changed)
            XCTAssertNil(library.entry(check.item.id))
            let loaded = try XCTUnwrap(check.next)
            XCTAssertEqual(loaded.asset.url, library.url(check.item))
            XCTAssertTrue(loaded.matchesCensorTracks(of: check.item))
        }
        // While a later probe is pending, Files may atomically replace this
        // earlier recording without changing its name or byte count.
        let url = library.url(first)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        let revision = await MediaFileIdentity.read(url)
        XCTAssertNotNil(revision)
        XCTAssertNotEqual(revision, cached.fileIdentity)
        let stale = MediaLibrary.SourceCheck(item: first, current: cached, samePath: true, candidate: cached,
                                            revision: revision, restoring: true)
        XCTAssertNil(stale.next)
        XCTAssertTrue(stale.replacedFile)
        XCTAssertTrue(stale.changed)
        await library.open(items)
        XCTAssertFalse(library.publish(stale))
        XCTAssertEqual(library.entry(first.id)?.fileIdentity, revision)
        for check in checks.dropFirst() { XCTAssertNotNil(library.entry(check.item.id)) }
    }

    func testOpeningSkipsUnchangedRecordingButRejectsStaleCompletionAndMissingFile() async throws {
        let (store, project, item) = try await recording()
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open([item])
        let before = try XCTUnwrap(library.entry(item.id))
        await library.open([item])
        XCTAssertTrue(library.entry(item.id)?.asset === before.asset)
        let url = library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await library.open([item])
        }
        await cancelled.value
        XCTAssertTrue(library.entry(item.id)?.asset === before.asset)
        let updates = await library.checkSources([item], restoring: true)
        let delayed = try XCTUnwrap(updates.first)
        XCTAssertTrue(delayed.changed)
        await library.open([item])
        let after = try XCTUnwrap(library.entry(item.id))
        XCTAssertNotEqual(after.fileIdentity, before.fileIdentity)
        XCTAssertFalse(library.publish(delayed))
        XCTAssertTrue(library.entry(item.id)?.asset === after.asset)
        try FileManager.default.removeItem(at: url)
        await library.open([item])
        XCTAssertNil(library.entry(item.id))
        XCTAssertNil(library.waveformSource(item))
    }

    @MainActor
    func testReplacingACachedRecordingDuringTheSafetyCopyCancelsRestore() async throws {
        let (store, project, item) = try await recording()
        let editor = EditorModel(project: project, store: store)
        defer { editor.retire(); editor.versionKeeper.flush() }
        await editor.library.open([item])
        let target = try XCTUnwrap(editor.saveVersion(name: "Before"))
        XCTAssertTrue(editor.renameProject("Newer edit"))
        let pending = editor.rootProject
        let path = editor.library.url(item)
        let bytes = try Data(contentsOf: path)
        var replaced = false
        let observation = editor.versionKeeper.$versions.sink { versions in
            guard !replaced, versions.first?.kind == .beforeOperation else { return }
            replaced = true
            do { try bytes.write(to: path, options: .atomic) }
            catch { XCTFail(error.localizedDescription) }
        }
        defer { observation.cancel() }
        do {
            try await editor.restoreVersion(target, asCopy: false)
            XCTFail("Restored a recording checked before the safety copy")
        } catch is MediaImportStorage.Changed {}
        XCTAssertTrue(replaced)
        XCTAssertEqual(editor.rootProject, pending)
        editor.undo()
        XCTAssertEqual(editor.rootProject, project)
    }

    @MainActor
    func testRestoringIdenticalProjectRevalidatesSameNameAndClearsSourceDraft() async throws {
        let (store, project, item) = try await recording()
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush(); store.thumbnailer.cancel(project.id) }
        await model.open()
        await model.fillMediaDetails()
        let version = try XCTUnwrap(model.saveVersion(name: "Before"))
        model.versionKeeper.flush()
        let session = WorkspaceSourceSession()
        XCTAssertTrue(session.open(item.id, model: model))
        let before = try XCTUnwrap(model.library.entry(item.id))
        let replacement = root.appendingPathComponent("replacement.m4a")
        try SampleMedia.makeTone(at: replacement, seconds: 1, frequency: 880)
        try Data(contentsOf: replacement).write(to: model.library.url(item), options: .atomic)
        try await model.restoreVersion(version, asCopy: false)
        let after = try XCTUnwrap(model.library.entry(item.id))
        XCTAssertNotEqual(after.fileIdentity, before.fileIdentity)
        XCTAssertNil(session.current(model))
        XCTAssertTrue(model.sourceRecording(item.id) === after.asset)
        XCTAssertTrue(session.open(item.id, model: model))
    }

    @MainActor
    func testRapidRelinkUndoRedoKeepsLatestChoiceAndChecksOnlyTheRestoredAsset() async throws {
        let (store, project, item) = try await recording()
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush(); store.thumbnailer.cancel(project.id) }
        await model.open()
        await model.fillMediaDetails()
        let before = try XCTUnwrap(model.library.entry(item.id))
        let file = root.appendingPathComponent("new.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1, frequency: 660)
        let changes = await model.relink(mediaID: item.id, to: file) { _ in true }
        XCTAssertNotNil(changes)
        let next = try XCTUnwrap(model.library.entry(item.id))
        try Data(contentsOf: file).write(to: model.library.url(item), options: .atomic)
        model.undo()
        model.redo()
        XCTAssertTrue(model.library.entry(item.id)?.asset === next.asset)
        model.undo()
        let deadline = Date().addingTimeInterval(5)
        while model.library.entry(item.id)?.asset === before.asset && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let refreshed = try XCTUnwrap(model.library.entry(item.id))
        XCTAssertEqual(refreshed.asset.url, before.asset.url)
        XCTAssertNotEqual(refreshed.fileIdentity, before.fileIdentity)
        model.redo()
        XCTAssertTrue(model.library.entry(item.id)?.asset === next.asset)
    }

    @MainActor
    func testSourceAndHistoryDoNotSubstituteAnotherMicrophoneByIndex() async throws {
        let (store, initial, item) = try await recording()
        var project = initial, wrong = item
        var stream = try XCTUnwrap(item.audioStreams?.first)
        stream.trackID += 10
        wrong.audioStreams = [stream]
        project.media = [wrong]
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.library.open([item])
        XCTAssertNil(model.sourceRecording(item.id))
        let checks = await model.library.checkSources([wrong], restoring: true)
        XCTAssertNil(try XCTUnwrap(checks.first).next)
    }

    @MainActor
    func testStillTileSurvivesRelinkDuringThermalPauseWithoutPublishingOldPicture() async throws {
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let thermal = BackgroundWork()
        let cache = ThumbnailCache(library: library, background: thermal)
        let original = root.appendingPathComponent("landscape.png")
        try SampleMedia.makeImage(at: original, width: 256, height: 128, color: SampleMedia.demoRed)
        let item = try await library.importFile(at: original)
        await library.open([item])
        let first = try XCTUnwrap(cache.frame(for: item, at: .zero))
        let warm = expectation(description: "Initial still")
        XCTAssertNil(cache.image(for: item, at: .zero) { image in
            XCTAssertGreaterThan(image?.width ?? 0, image?.height ?? 0)
            warm.fulfill()
        })
        await fulfillment(of: [warm], timeout: 10)
        XCTAssertNotNil(cache.image(for: item, at: Time(seconds: 1)) { _ in XCTFail("Expected warm hit") })
        cache.trim()
        thermal.setPaused(true)
        defer { thermal.setPaused(false); cache.removeAll() }
        let stale = expectation(description: "Old cover released")
        XCTAssertNil(cache.image(for: item, at: .zero) { image in
            XCTAssertNil(image)
            stale.fulfill()
        })
        let oldTile = cache.observe(first) { _ in XCTFail("Offscreen tile") }
        oldTile?.cancel()
        let replacement = root.appendingPathComponent("portrait.png")
        try SampleMedia.makeImage(at: replacement, width: 128, height: 256, color: SampleMedia.demoBlue)
        try Data(contentsOf: replacement).write(to: library.url(item), options: .atomic)
        await library.open([item])
        let second = try XCTUnwrap(cache.frame(for: item, at: .zero))
        XCTAssertNotEqual(first, second)
        let visible = expectation(description: "Visible replacement")
        let tile = cache.observe(second) { image in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertGreaterThan(image?.height ?? 0, image?.width ?? 0)
            visible.fulfill()
        }
        thermal.setPaused(false)
        await fulfillment(of: [stale, visible], timeout: 10)
        tile?.cancel()
        let ready = cache.image(for: item, at: .zero) { _ in XCTFail("Expected updated still") }
        XCTAssertGreaterThan(ready?.height ?? 0, ready?.width ?? 0)
    }

    @MainActor
    func testThumbnailChangesAfterUndoAndSameFilenameReplacement() async throws {
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let cache = ThumbnailCache(library: library)
        let a = root.appendingPathComponent("first.mov"), b = root.appendingPathComponent("next.mov")
        try await SampleMedia.makeVideo(at: a, width: 320, height: 180, seconds: 1, color: SampleMedia.demoRed)
        try await SampleMedia.makeVideo(at: b, width: 180, height: 320, seconds: 1, color: SampleMedia.demoBlue)
        let first = try await library.importFile(at: a)
        var second = try await library.importFile(at: b)
        second.id = first.id
        func thumbnail(_ item: MediaItem, at time: Time = .zero, exact: Bool = false) async throws -> CGImage {
            let ready = expectation(description: "Thumbnail")
            var image: CGImage?
            if let known = cache.image(for: item, at: time, exact: exact, completion: { image = $0; ready.fulfill() }) {
                image = known
                ready.fulfill()
            }
            await fulfillment(of: [ready], timeout: 10)
            return try XCTUnwrap(image)
        }
        let old = try await thumbnail(first)
        XCTAssertGreaterThan(old.width, old.height)
        let oldFrame = try await thumbnail(first, at: Time(seconds: 0.39), exact: true)
        XCTAssertGreaterThan(oldFrame.width, oldFrame.height)
        await library.open([second])
        let next = try await thumbnail(second)
        XCTAssertLessThan(next.width, next.height)
        let nextFrame = try await thumbnail(second, at: Time(seconds: 0.39), exact: true)
        XCTAssertLessThan(nextFrame.width, nextFrame.height)
        library.selectSource(first)
        let undo = try await thumbnail(first, at: ThumbnailCache.step)
        XCTAssertGreaterThan(undo.width, undo.height)
        let undoFrame = try await thumbnail(first, at: Time(seconds: 0.39), exact: true)
        XCTAssertGreaterThan(undoFrame.width, undoFrame.height)
        try Data(contentsOf: b).write(to: library.url(first), options: .atomic)
        await library.open([first])
        let changed = try await thumbnail(first)
        XCTAssertLessThan(changed.width, changed.height)
        let changedFrame = try await thumbnail(first, at: Time(seconds: 0.39), exact: true)
        XCTAssertLessThan(changedFrame.width, changedFrame.height)
    }
}
