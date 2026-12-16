import EditorCore
import XCTest
@testable import Editor

final class RelinkVersionTests: XCTestCase {
    @MainActor
    func testRestoreInPlaceUndoAndRedoSwitchBothRecordings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Interview")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        for i in 0..<2 {
            let source = root.appendingPathComponent("Old-\(i).m4a")
            try SampleMedia.makeTone(at: source, seconds: 1)
            let item = try await library.importFile(at: source)
            project.media.append(item)
        }
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(project.id)
        }
        let version = try XCTUnwrap(model.saveVersion(name: "Before relinking"))
        let replacement = root.appendingPathComponent("New.m4a")
        try SampleMedia.makeTone(at: replacement, seconds: 1, frequency: 880)
        for item in project.media {
            let before = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["First"])
            try model.transcripts.saveDetected([item.id: before], streams: [item.id: [0]], chosen: [item.id])
            let changes = await model.relink(mediaID: item.id, to: replacement) { _ in true }
            XCTAssertNotNil(changes)
            let after = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Second"])
            try model.transcripts.save(after, streams: [0])
        }
        let newer = model.rootProject
        let restoredID = try await model.restoreVersion(version, asCopy: false)
        XCTAssertEqual(restoredID, project.id)
        for item in project.media {
            XCTAssertEqual(model.transcripts.transcript(item.id)?.speakers, ["First"])
            XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0])
        }
        model.undo()
        XCTAssertEqual(model.rootProject.media, newer.media)
        for item in project.media {
            XCTAssertEqual(model.transcripts.transcript(item.id)?.speakers, ["Second"])
            XCTAssertNil(model.transcripts.confirmedMicrophones[item.id])
        }
        model.redo()
        XCTAssertEqual(model.rootProject.media, project.media)
        for item in project.media {
            XCTAssertEqual(model.transcripts.transcript(item.id)?.speakers, ["First"])
            XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0])
        }
    }
}
