import EditorCore
import Foundation
import XCTest
@testable import Editor

final class ProjectPublicationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReplacementDuringEncodingKeepsLatestSequenceAndDiscardsDraft() throws {
        let store = ProjectStore(root: root)
        let base = try store.create(name: "Opening")
        let file = store.folder(base.id).appendingPathComponent("project.json")
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(file))
        var local = base
        local.name = "Rename"
        let draft = try ProjectFile.encode(local)

        // Files restored a newer timeline after the preflight, before publication.
        var restored = base
        let sequence = try restored.newSequence(name: "New voiceover")
        try ProjectFile.encode(restored).write(to: file, options: .atomic)
        XCTAssertThrowsError(try ProjectWrite.publish(draft, to: file, replacing: revision)) { error in
            guard case ProjectStore.Failure.changed = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertThrowsError(try store.saveChanges(local, from: base))
        XCTAssertNotNil(try store.open(base.id).nestedSequence(sequence))
        let contents = try FileManager.default.contentsOfDirectory(atPath: store.folder(base.id).path)
        XCTAssertFalse(contents.contains { $0.hasPrefix(".project-") })
        try store.rename(base.id, to: "Reviewed")
        let reopened = try ProjectStore(root: root).open(base.id)
        XCTAssertEqual(reopened.name, "Reviewed")
        XCTAssertNotNil(reopened.nestedSequence(sequence))
    }

    func testMissingOrNewlyAppearedFileIsNotOverwritten() throws {
        let store = ProjectStore(root: root)
        let base = try store.create(name: "Original")
        let file = store.folder(base.id).appendingPathComponent("project.json")
        var local = base
        local.name = "Pending"
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try store.saveChanges(local, from: base))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try ProjectFile.encode(base).write(to: file, options: .atomic)
        XCTAssertThrowsError(try store.saveChanges(local, from: nil))
        XCTAssertEqual(try store.open(base.id), base)
        try store.saveChanges(local, from: base)
        XCTAssertEqual(try store.open(base.id), local)
    }

    func testNewTimelineAndConsecutiveAutosavesUsePublishedRevision() throws {
        let store = ProjectStore(root: root)
        let fresh = Project(name: "First")
        try store.saveChanges(fresh, from: nil)
        var second = fresh
        let sequence = try second.newSequence(name: "Additional take")
        try store.saveChanges(second, from: fresh)
        var third = second
        third.name = "Third"
        try store.saveChanges(third, from: second)
        XCTAssertThrowsError(try store.saveChanges(second, from: fresh))
        let reopened = try ProjectStore(root: root).open(fresh.id)
        XCTAssertEqual(reopened, third)
        XCTAssertNotNil(reopened.nestedSequence(sequence))
    }
}
