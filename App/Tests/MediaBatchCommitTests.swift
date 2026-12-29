import Combine
import EditorCore
import XCTest
@testable import Editor

final class MediaBatchCommitTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    @MainActor
    private func finish(_ model: EditorModel) {
        model.store.thumbnailer.cancel(model.rootProject.id)
        model.release()
        model.versionKeeper.flush()
    }

    private func sample(_ folder: String, frequency: Double) throws -> URL {
        let directory = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Mic.m4a")
        try SampleMedia.makeTone(at: url, seconds: 1, frequency: frequency)
        return url
    }

    @MainActor
    func testFilesBatchAfterBackgroundSaveIsReadableImmediatelyAndUndoesTogether() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let a = try sample("A", frequency: 220)
        let b = try sample("B", frequency: 880)
        let missing = root.appendingPathComponent("Missing.m4a")
        // A delayed picker may finish after the scene's last save.
        model.close()
        await model.importFiles([a, missing, b])
        XCTAssertFalse(model.isImporting)
        XCTAssertTrue(model.message?.contains("2 of 3") == true)
        let reopened = try ProjectStore(root: store.root).open(project.id)
        XCTAssertEqual(reopened.media.map(\.name), ["Mic", "Mic"])
        XCTAssertTrue(model.pendingImports.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.importReceipts(project.id).path), [])
        XCTAssertEqual(Set(reopened.media.map(\.fileName)).count, 2)
        XCTAssertEqual(reopened.audioTracks.flatMap(\.clips).map(\.mediaID), reopened.media.map(\.id))
        for (item, url) in zip(reopened.media, [a, b]) {
            XCTAssertEqual(try Data(contentsOf: model.library.url(item)), try Data(contentsOf: url))
        }
        model.undo()
        XCTAssertTrue(model.rootProject.media.isEmpty)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testBatchOnlyReportsUnchangedFilesAndNeverPublishesStaleTracks() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let a = try await model.library.stageImport(at: sample("A", frequency: 220))
        let b = try await model.library.stageImport(at: sample("B", frequency: 880))
        let replacement = model.library.url(a.item)
        try Data([42]).write(to: replacement, options: .atomic)
        let accepted = await model.commitImports([a, b])
        XCTAssertEqual(accepted, [b.item.id])
        XCTAssertNil(model.library.entry(a.item.id))
        XCTAssertNotNil(model.library.entry(b.item.id))
        XCTAssertEqual(try Data(contentsOf: replacement), Data([42]))
        XCTAssertEqual(try ProjectStore(root: store.root).open(project.id).media.map(\.id), [b.item.id])
        XCTAssertTrue(model.message?.contains("1 of 2") == true)
    }

    @MainActor
    func testDeferredBatchWaitsForDragAndHonoursAnotherWindowSave() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let item = try await model.library.stageImport(at: sample("A", frequency: 220))
        model.beginDrag()
        await model.commitImports([item])
        XCTAssertEqual(model.rootProject, project)
        var other = project
        other.name = "Other window"
        try store.save(other)
        model.cancelDrag()
        XCTAssertEqual(model.rootProject.media.map(\.id), [item.item.id])
        XCTAssertNotNil(model.saveConflict)
        XCTAssertEqual(try ProjectStore(root: store.root).open(project.id), other)
        XCTAssertTrue(model.canUndo)
    }

    @MainActor
    func testBatchPlacedAfterDragDiscoversDetailsWithoutUndoingASplit() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let item = try await model.library.stageImport(at: sample("A", frequency: 220))
        let ready = expectation(description: "The recording gets a codec label after placement")
        let observation = model.$history
            .first { $0.project.panel.entry(item.item.id)?.details?.audioCodec != nil }
            .sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        model.beginDrag()
        await model.commitImports([item])
        XCTAssertTrue(model.project.media.isEmpty)
        model.cancelDrag()

        // Split synchronously before the panel scan can deliver a result.
        let clip = try XCTUnwrap(model.project.audioTracks.first?.clips.first)
        XCTAssertTrue(model.edit("Split") { _ = try $0.split(clip.id, at: Time(seconds: 0.5)) })
        let tracks = model.project.tracks
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(model.project.tracks, tracks)
        XCTAssertEqual(model.undoName, "Split")
        model.undo()
        XCTAssertEqual(model.project.audioTracks.first?.clips, [clip])
        XCTAssertEqual(model.project.panel.entry(item.item.id)?.details?.audioCodec, "AAC")
        model.undo()
        XCTAssertEqual(model.rootProject, project)
        model.redo()
        model.redo()
        XCTAssertEqual(model.project.tracks, tracks)
        XCTAssertEqual(model.project.panel.entry(item.item.id)?.details?.audioCodec, "AAC")
    }

    @MainActor
    func testImportDetailsLeaveDragSnapshotAloneUntilRelease() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Cut")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: sample("A", frequency: 220))
        project.media = [item]
        try project.append(media: item.id, toTrack: project.audioTracks[0].id)
        try store.save(project)
        // Launch scans all existing media. A completed import scans only its batch.
        for batch: [MediaItem]? in [nil, [item]] {
            let model = EditorModel(project: project, store: store)
            defer { finish(model) }
            let drag = try XCTUnwrap(TimelineDragSession(model))
            await model.fillMediaDetails(for: batch)
            XCTAssertEqual(model.project, project)
            XCTAssertFalse(drag.finish(model, action: "Move"))
            XCTAssertEqual(model.project.panel.entry(item.id)?.details?.audioCodec, "AAC")
            XCTAssertFalse(model.canUndo)
        }
    }

    @MainActor
    func testImportDetailsSkipReplacedFileWithoutDroppingOtherLabels() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let a = try await model.library.stageImport(at: sample("A", frequency: 220))
        let b = try await model.library.stageImport(at: sample("B", frequency: 440))
        let items = [a.item, b.item]
        XCTAssertTrue(model.editProject("Add media") { $0.media = items })
        let url = model.library.url(a.item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        await model.fillMediaDetails(for: items, revisions: [a.item.fileName: a.revision, b.item.fileName: b.revision])
        XCTAssertNil(model.project.panel.entry(a.item.id)?.details)
        XCTAssertEqual(model.project.panel.entry(b.item.id)?.details?.audioCodec, "AAC")
    }

    @MainActor
    func testStartupScansDoNotTurnABlockedMoveIntoACommit() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Cut")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        var item = try await library.importFile(at: sample("A", frequency: 220))
        let streams = try XCTUnwrap(item.audioStreams)
        item.audioStreams = nil // an older project
        project.media = [item]
        let track = project.audioTracks[0].id
        let first = try project.append(media: item.id, toTrack: track)
        try project.append(media: item.id, toTrack: track)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let drag = try XCTUnwrap(TimelineDragSession(model))
        await model.fillMediaDetails()
        await model.fillAudioStreams(for: model.rootProject.media, afterDrag: true)
        XCTAssertEqual(model.project, project)
        // The second clip blocks this short move. The first lands back where it started.
        XCTAssertTrue(model.edit("Move") {
            _ = try $0.moveGrouped(first.id, toTrack: track, start: Time(seconds: 0.25))
        })
        XCTAssertFalse(drag.finish(model, action: "Move"))
        XCTAssertEqual(model.project.tracks, project.tracks)
        XCTAssertEqual(model.project.media.first?.audioStreams, streams)
        XCTAssertEqual(model.project.panel.entry(item.id)?.details?.audioCodec, "AAC")
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testCancelledOrRetiredBatchReturnsNoIDsOrTracks() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        for retire in [false, true] {
            let item = try await model.library.stageImport(at: sample("A", frequency: 220))
            if retire { model.retire() }
            let ids = await Task { @MainActor in
                if !retire { withUnsafeCurrentTask { $0?.cancel() } }
                return await model.commitImports([item])
            }.value
            XCTAssertTrue(ids.isEmpty)
            XCTAssertNil(model.library.entry(item.item.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: model.library.url(item.item).path))
            XCTAssertEqual(try ProjectStore(root: store.root).open(project.id), project)
        }
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testCancellingFilesAtSecondItemDiscardsTheFirstCopyAndKeepsBothOriginals() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let files = try [sample("A", frequency: 220), sample("B", frequency: 880)]
        let contents = try files.map { try Data(contentsOf: $0) }
        let progress = model.galleryImport
        var cancelled = false
        let observation = progress.$current.sink { current in
            if current == 2 {
                XCTAssertTrue(progress.canCancel && progress.isFiles)
                cancelled = true
                progress.cancel()
            }
        }
        defer { observation.cancel() }
        await model.importFiles(files)
        XCTAssertTrue(cancelled)
        XCTAssertFalse(model.isImporting || progress.isRunning || progress.canCancel)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertEqual(try ProjectStore(root: store.root).open(project.id), project)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.mediaFolder(project.id).path).isEmpty)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, contents)
    }

    @MainActor
    func testLateImportAfterSequenceSwitchGoesOnlyToProjectBinEvenDuringDrag() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Cut")
        let sequence = try project.newSequence(name: "Other timeline")
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let item = try await model.library.stageImport(at: sample("A", frequency: 220))
        let destination = model.timelinePath
        XCTAssertTrue(model.openSequence(sequence))
        model.beginDrag()
        await model.commitImports([item], at: .zero, path: destination)
        XCTAssertEqual(model.rootProject, project)
        model.cancelDrag()
        XCTAssertTrue(model.message?.contains("Project bin only") == true)
        let saved = try ProjectStore(root: store.root).open(project.id)
        XCTAssertEqual(saved.tracks, project.tracks)
        XCTAssertEqual(saved.nested, project.nested)
        XCTAssertNotNil(saved.mediaItem(item.item.id))
        model.undo()
        XCTAssertEqual(model.rootProject, project)
    }

    @MainActor
    func testLateFilesReplacementKeepsFirstSelectionOnly() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let first = try sample("First", frequency: 220)
        let second = try sample("Second", frequency: 330)
        let substitute = try Data(contentsOf: sample("Another", frequency: 440))
        let observer = model.galleryImport.$current.sink { current in
            if current == 2 {
                do { try substitute.write(to: second, options: .atomic) }
                catch { XCTFail(error.localizedDescription) }
            }
        }
        defer { observer.cancel() }
        await model.importFiles([first, second])
        let reopened = try ProjectStore(root: store.root).open(project.id)
        XCTAssertEqual(reopened.media.count, 1)
        XCTAssertTrue(model.message?.contains("1 of 2") == true)
        let accepted = try XCTUnwrap(reopened.media.first)
        XCTAssertEqual(try Data(contentsOf: model.library.url(accepted)), try Data(contentsOf: first))
        XCTAssertEqual(try Data(contentsOf: second), substitute)
        model.undo()
        XCTAssertTrue(model.rootProject.media.isEmpty)
    }

    @MainActor
    func testSecondWindowCannotCopyFirstProbeBeforeCancellation() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        let other = EditorModel(project: project, store: store)
        defer { finish(model); finish(other) }
        let files = try [sample("A", frequency: 220), sample("B", frequency: 880)]
        var copied = false
        let progress = model.galleryImport
        let observer = progress.$checking.sink { step in
            guard step?.index == 2 else { return }
            do {
                let media = store.mediaFolder(project.id)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.path).count, 1)
                XCTAssertTrue(other.saveNow())
                let duplicate = try store.duplicate(project.id)
                let folder = store.mediaFolder(duplicate.id)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
                copied = true
            } catch { XCTFail(error.localizedDescription) }
            progress.cancel()
        }
        defer { observer.cancel() }
        await model.importFiles(files)
        XCTAssertTrue(copied)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertTrue(model.pendingImports.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.mediaFolder(project.id).path).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.importReceipts(project.id).path), [])
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testProjectMediaDragFollowsOnlyTheBackgroundPanelScan() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Drag")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let mic = try await library.importFile(at: sample("A", frequency: 220))
        project.media = [mic]
        try project.setRating(3, of: [mic.id])
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let zoom = TimelineZoom()
        let provider = ProjectItemTransfer.provider(model: model, item: mic.id, source: mic, zoom: zoom)
        defer { withExtendedLifetime(provider) {} }
        let drag = try XCTUnwrap(zoom.projectDrag)
        let landing = try XCTUnwrap(drag.plan.landing(at: .zero, track: nil))
        await model.fillMediaDetails()
        let scanned = model.project
        XCTAssertEqual(scanned.panel.entry(mic.id)?.details?.audioCodec, "AAC")
        XCTAssertTrue(drag.matches(project, scanned)) // the surface can redraw after release
        let item = try XCTUnwrap(drag.source.resolve(in: model.rootProject, path: []))
        XCTAssertTrue(model.placeItem(item, at: landing.start, track: landing.track))
        XCTAssertEqual(model.project.track(landing.track)?.clips.first?.mediaID, mic.id)
        model.undo()
        XCTAssertEqual(model.project, scanned)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.editProject("Rate") { try $0.setRating(4, of: [mic.id]) })
        XCTAssertNil(drag.source.resolve(in: model.rootProject, path: []))
    }
}
