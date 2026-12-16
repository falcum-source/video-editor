import EditorCore
import XCTest
@testable import Editor

final class RelinkIntakeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @MainActor
    func testDuplicateCannotIncludeReplacementAwaitingApprovalOrAutosave() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Two windows")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "take.m4a", duration: Time(seconds: 4), hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let replacement = root.appendingPathComponent("Private.m4a")
        try SampleMedia.makeTone(at: replacement, seconds: 1)
        let original = try Data(contentsOf: replacement)
        let files = FileManager.default
        let media = store.mediaFolder(project.id)
        func duplicateMedia() throws -> [String] {
            let copy = try store.duplicate(project.id)
            return try files.contentsOfDirectory(atPath: store.mediaFolder(copy.id).path)
        }
        var prompts = 0
        let declined = await model.relink(mediaID: item.id, to: replacement) { _ in
            prompts += 1
            do {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: media.path).count, 1)
                let during = try duplicateMedia()
                XCTAssertTrue(during.isEmpty)
                let relaunched = ProjectStore(root: store.root)
                let copy = try relaunched.duplicate(project.id)
                XCTAssertTrue(try files.contentsOfDirectory(atPath: relaunched.mediaFolder(copy.id).path).isEmpty)
            } catch { XCTFail(error.localizedDescription) }
            return false
        }
        XCTAssertNil(declined)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(try store.open(project.id), project)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: media.path).isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: store.importReceipts(project.id).path).isEmpty)

        let accepted = await model.relink(mediaID: item.id, to: replacement) { _ in true }
        XCTAssertNotNil(accepted)
        XCTAssertTrue(try duplicateMedia().isEmpty)
        XCTAssertTrue(model.saveNow())
        let saved = try XCTUnwrap(model.rootProject.mediaItem(item.id))
        XCTAssertEqual(try duplicateMedia(), [saved.fileName])
        XCTAssertTrue(try files.contentsOfDirectory(atPath: store.importReceipts(project.id).path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: replacement), original)
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent(saved.fileName)), original)
    }

    @MainActor
    func testAutomaticMatchCannotRedirectAReturnedOriginalOrFollowAReplacement() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Returned")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "Voice.m4a", duration: Time(seconds: 0.5), hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let card = root.appendingPathComponent("Card")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
        let candidate = card.appendingPathComponent(item.fileName)
        try SampleMedia.makeTone(at: candidate, seconds: 1)
        let picked = try XCTUnwrap(MediaFileIdentity.readOnWorker(candidate))
        let bytes = try Data(contentsOf: candidate)
        try bytes.write(to: candidate, options: .atomic)
        let changed = await model.relink(mediaID: item.id, to: candidate, automatic: picked)
        XCTAssertNil(changed)
        XCTAssertEqual(model.rootProject, project)
        let media = store.mediaFolder(project.id)
        let original = media.appendingPathComponent(item.fileName)
        let newer = try XCTUnwrap(MediaFileIdentity.readOnWorker(candidate))
        try Data([7]).write(to: original)
        model.message = nil
        let restored = await model.relink(mediaID: item.id, to: candidate, automatic: newer)
        XCTAssertNil(restored)
        XCTAssertTrue(model.message?.contains("is back") == true)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.path), [item.fileName])
        XCTAssertEqual(try Data(contentsOf: original), Data([7]))
        XCTAssertEqual(try Data(contentsOf: candidate), bytes)

        let moved = root.appendingPathComponent("Moved.m4a")
        try FileManager.default.moveItem(at: original, to: moved)
        let notes = try await model.relinkMatchingFiles(in: card, names: [item.id: item.fileName])
        XCTAssertTrue(notes.isEmpty)
        let linked = try XCTUnwrap(model.rootProject.mediaItem(item.id))
        XCTAssertNotEqual(linked.fileName, item.fileName)
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent(linked.fileName)), bytes)
        XCTAssertEqual(try Data(contentsOf: moved), Data([7]))
    }

    @MainActor
    func testCancelDuringApprovalKeepsSavedProjectAndReleasesReceipt() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Cancel")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "Voice.m4a", duration: Time(seconds: 4), hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let candidate = root.appendingPathComponent(item.fileName)
        try SampleMedia.makeTone(at: candidate, seconds: 1)
        let task = Task { @MainActor in
            await model.relink(mediaID: item.id, to: candidate) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        let result = await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(result)
        XCTAssertEqual(try store.open(project.id), project)
        let files = FileManager.default
        XCTAssertTrue(try files.contentsOfDirectory(atPath: store.mediaFolder(project.id).path).isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: store.importReceipts(project.id).path).isEmpty)
        XCTAssertTrue(files.fileExists(atPath: candidate.path))
    }
}
