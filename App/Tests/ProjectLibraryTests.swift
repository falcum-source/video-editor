import EditorCore
import XCTest
@testable import Editor

/// The projects list: summaries, duplicating, renaming, deleting, and opening and closing through the session.
final class ProjectLibraryTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-tests-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() -> ProjectStore { ProjectStore(root: root) }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testSummariesAreWrittenAndReadBack() throws {
        let store = makeStore()
        var trip = try store.create(name: "  Trip ", settings: ProjectSettings(width: 1280, height: 720, frameRate: .fps25))
        XCTAssertEqual(trip.name, "Trip")
        Thread.sleep(forTimeInterval: 0.02)
        try store.create(name: "")
        XCTAssertEqual(store.summaries.map(\.name), ["Untitled", "Trip"])
        XCTAssertTrue(exists(store.folder(trip.id).appendingPathComponent("summary.json")))
        let created = try XCTUnwrap(store.summary(trip.id)).created
        Thread.sleep(forTimeInterval: 0.02)
        trip.name = "Trip 2"
        try store.save(trip)
        XCTAssertEqual(store.summaries.first?.name, "Trip 2")

        let again = makeStore()
        XCTAssertEqual(again.summaries.map(\.name), ["Trip 2", "Untitled"])
        let summary = try XCTUnwrap(again.summary(trip.id))
        XCTAssertEqual(summary.created.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(summary.settings.frameRate, .fps25)
        XCTAssertNil(summary.thumbnailURL)
    }

    func testOlderProjectsWithoutASummary() throws {
        let store = makeStore()
        let project = try store.create(name: "Old")
        try FileManager.default.removeItem(at: store.folder(project.id).appendingPathComponent("summary.json"))
        let again = makeStore()
        XCTAssertEqual(again.summary(project.id)?.name, "Old")
        // Written for next time.
        XCTAssertTrue(exists(store.folder(project.id).appendingPathComponent("summary.json")))
    }

    func testDuplicateSkipsPrivateTakesButCopiesOrdinaryUnusedMedia() throws {
        let store = makeStore()
        let project = try store.create(name: "Interview")
        let journal = VoiceOverRecovery(project: project.id, media: store.mediaFolder(project.id))
        let active = UUID(), interrupted = UUID(), other = UUID()
        defer { for id in [active, interrupted] { journal.forget(id) } }
        for id in [active, interrupted, other] {
            try Data([1, 2]).write(to: journal.recording(id))
            if id != other { journal.began(id) }
        }
        journal.stopped(interrupted)
        journal.release(interrupted)
        let copy = try store.duplicate(project.id)
        let folder = store.mediaFolder(copy.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       [journal.recording(other).lastPathComponent])
        XCTAssertTrue(exists(journal.recording(active)))
        let take = try XCTUnwrap(journal.pending(in: project).first)
        XCTAssertEqual(take.id, interrupted)
        try journal.discard(take, in: project, exports: store.exportSources)
    }

    func testDuplicateRefusesChangedSourcesIncludingOfflineVersionMedia() throws {
        let store = makeStore()
        var project = try store.create(name: "Cut")
        let folder = store.folder(project.id)
        let media = store.mediaFolder(project.id)
        let file = folder.appendingPathComponent("project.json")
        let movie = MediaItem(name: "Dialogue", kind: .video, fileName: "A.mov", duration: Time(seconds: 3),
                              width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [movie]
        try store.save(project)
        let original = media.appendingPathComponent(movie.fileName)
        try Data([1]).write(to: original)
        var older = project
        older.media[0].fileName = "Old.mov"
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(file))
        func reviewed() throws -> ProjectCopySources {
            try ProjectCopySources(folder: folder, project: project, revision: revision, restoring: older)
        }
        let missing = try reviewed()
        XCTAssertTrue(missing.unchanged)
        try Data([2]).write(to: media.appendingPathComponent("Old.mov"))
        XCTAssertFalse(missing.unchanged)
        let beforeReplacement = try reviewed()
        try Data([3]).write(to: original, options: .atomic)
        XCTAssertFalse(beforeReplacement.unchanged)
        let beforeRevision = try reviewed()
        var next = project
        next.name = "Updated"
        try store.save(next)
        XCTAssertFalse(beforeRevision.unchanged)
        let stable = try store.duplicate(next.id, restoring: older)
        XCTAssertEqual(stable.name, "Updated copy")
        XCTAssertEqual(try Data(contentsOf: store.mediaFolder(stable.id).appendingPathComponent("A.mov")), Data([3]))
    }

    func testDuplicateRenameDelete() throws {
        let store = makeStore()
        let project = try store.create(name: "Trip")
        try Data("media".utf8).write(to: store.mediaFolder(project.id).appendingPathComponent("a.mov"))
        let copy = try store.duplicate(project.id)
        XCTAssertEqual(copy.name, "Trip copy")
        XCTAssertNotEqual(copy.id, project.id)
        XCTAssertEqual(store.summaries.first?.id, copy.id)
        XCTAssertTrue(exists(store.mediaFolder(copy.id).appendingPathComponent("a.mov")))
        XCTAssertEqual(try store.open(copy.id).id, copy.id)
        let hidden = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(hidden, [])

        try store.rename(copy.id, to: "Renamed")
        XCTAssertEqual(store.summary(copy.id)?.name, "Renamed")
        XCTAssertEqual(try store.open(copy.id).name, "Renamed")
        XCTAssertThrowsError(try store.rename(copy.id, to: "  "))

        XCTAssertTrue(store.delete(copy.id))
        XCTAssertFalse(store.contains(copy.id))
        XCTAssertFalse(exists(store.folder(copy.id)))
        XCTAssertThrowsError(try store.open(copy.id))
        XCTAssertEqual(store.projects.map(\.id), store.summaries.map(\.id))
    }

    @MainActor
    func testLibraryOpenHonoursCancellationBeforePublishingAProject() async throws {
        let store = makeStore()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = AppSession(store: store, defaults: defaults)
        let project = try store.create(name: "Interview")
        let path = store.folder(project.id).appendingPathComponent("Transcripts")
        let saved = Transcript(mediaID: UUID(), locale: "en", words: [
            TranscriptWord(text: "Still here", start: .zero, duration: Time(seconds: 1))
        ])
        try TranscriptStore(folder: path).save(saved, streams: [0])

        var checks = 0
        try await session.openFromLibrary(project.id) {
            checks += 1
            return checks == 1
        }
        XCTAssertNil(session.current)
        XCTAssertNil(session.lastProjectID)
        try await session.openFromLibrary(project.id) {
            checks += 1
            if checks == 4 { XCTAssertTrue(session.closeProject()) }
            return true
        }
        XCTAssertNil(session.current)
        XCTAssertNil(session.lastProjectID)

        try await session.openFromLibrary(project.id) { true }
        XCTAssertEqual(session.current?.transcripts.transcript(saved.mediaID), saved)
        XCTAssertEqual(session.lastProjectID, project.id)
        XCTAssertTrue(session.closeProject())
    }

    @MainActor
    func testSessionOpensAndClosesProjects() throws {
        let store = makeStore()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-tests"))
        defaults.removePersistentDomain(forName: "library-tests")
        let session = AppSession(store: store, defaults: defaults)
        XCTAssertNil(session.current)
        let model = try session.newProject(name: "First", settings: ProjectSettings(frameRate: .fps30))
        XCTAssertTrue(session.current === model)
        XCTAssertEqual(session.lastProjectID, model.project.id)

        // A change, saved when the project is closed.
        XCTAssertTrue(model.setProjectSettings(frameRate: .fps60))
        XCTAssertTrue(model.renameProject("Sixty"))
        session.closeProject()
        XCTAssertNil(session.current)
        let saved = try store.open(model.project.id)
        XCTAssertEqual(saved.settings.frameRate, .fps60)
        XCTAssertEqual(saved.name, "Sixty")
        // Remembered, but not opened by itself.
        XCTAssertEqual(AppSession(store: store, defaults: defaults).lastProjectID, model.project.id)

        let reopened = try session.openProject(model.project.id)
        XCTAssertFalse(reopened === model)
        try session.renameProject(reopened.project.id, to: "Renamed")
        XCTAssertEqual(store.summary(reopened.project.id)?.name, "Renamed")
        let copy = try session.duplicateProject(reopened.project.id)
        XCTAssertEqual(copy.name, "Renamed copy")
        XCTAssertTrue(session.deleteProject(reopened.project.id))
        XCTAssertNil(session.current)
        XCTAssertNil(session.lastProjectID)
        defaults.removePersistentDomain(forName: "library-tests")
    }

    func testCopyDetectsSidecarChangesAndLoadedRecordingReplacement() throws {
        let store = makeStore()
        var project = try store.create(name: "Review")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: Time(seconds: 2), hasAudio: true)
        project.media.append(item)
        try store.save(project)
        let folder = store.folder(project.id)
        let url = store.mediaFolder(project.id).appendingPathComponent(item.fileName)
        try Data([4]).write(to: url)
        let loaded = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(folder.appendingPathComponent("project.json")))
        func check() throws -> ProjectCopySources {
            try ProjectCopySources(folder: folder, project: project, revision: revision, opened: [item.fileName: loaded])
        }
        let transcripts = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"), media: project.media)
        let before = try check()
        let first = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["One"])
        try transcripts.save(first, streams: [0])
        XCTAssertFalse(before.unchanged)
        let corrected = try check()
        try transcripts.save(Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Other"]), streams: [0])
        XCTAssertFalse(corrected.unchanged)
        let aliases = folder.appendingPathComponent(".optimized-audio-sources.json")
        try Data("{}".utf8).write(to: aliases)
        let bound = try check()
        XCTAssertTrue(bound.unchanged)
        try FileManager.default.removeItem(at: aliases)
        XCTAssertFalse(bound.unchanged)
        try Data([4]).write(to: url, options: .atomic)
        XCTAssertThrowsError(try check())
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(try check().unchanged, "A genuinely offline file can still be recovered unlinked")
    }
}
