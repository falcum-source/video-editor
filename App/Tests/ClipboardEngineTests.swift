import EditorCore
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Editor

/// Copy, cut and paste of clips, several selected clips, groups and paste attributes on a real model
/// (EditorModel+Clipboard.swift). A named pasteboard of the test's own keeps the device's clipboard alone.
final class ClipboardEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private var pasteboard: UIPasteboard!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("clipboard-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        pasteboard = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name("clipboard-tests-" + UUID().uuidString), create: true))
    }

    override func tearDownWithError() throws {
        if let pasteboard { UIPasteboard.remove(withName: pasteboard.name) }
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo(_ store: ProjectStore) async throws -> EditorModel {
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    private func makeStore() -> ProjectStore { ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true)) }

    func testCopyAndPasteOnTheSameTimeline() async throws {
        let model = try await openDemo(makeStore())
        let v1 = await MainActor.run { model.project.videoTracks[0].id }
        func clips() -> [Clip] { model.project.track(v1)?.clips ?? [] }
        let first = await MainActor.run { () -> Clip in
            let first = clips()[0]
            model.select(first.id)
            XCTAssertFalse(model.canPasteClips(from: pasteboard))
            XCTAssertTrue(model.copySelection(to: pasteboard))
            XCTAssertTrue(model.canPasteClips(from: pasteboard))
            return first
        }
        let board = await MainActor.run { model.clipboardContents(from: pasteboard) }
        XCTAssertEqual(board?.clipCount, 1)
        let pasted = await model.pasteClips(board, at: Time(seconds: 20))
        await MainActor.run {
            defer { model.close() }
            XCTAssertTrue(pasted)
            XCTAssertEqual(model.undoName, "Paste")
            XCTAssertEqual(clips().count, 4)
            XCTAssertEqual(clips().last?.start, Time(seconds: 20))
            XCTAssertNotEqual(clips().last?.id, first.id)
            XCTAssertEqual(model.selection, clips().last?.id)
            XCTAssertEqual(model.project.problems(), [])
            model.undo()
            XCTAssertEqual(clips().count, 3)
        }
    }

    func testPasteIntoAnotherProjectCopiesTheFiles() async throws {
        let store = makeStore()
        let a = try await openDemo(store)
        let b = try await openDemo(store)
        let board = await MainActor.run { () -> ClipClipboard? in
            // Everything on A's V1.
            a.select(a.project.videoTracks[0].clips.map(\.id))
            XCTAssertEqual(a.selectedIDs.count, 3)
            XCTAssertTrue(a.copySelection(to: pasteboard))
            return a.clipboardContents(from: pasteboard)
        }
        let copied = try XCTUnwrap(board)
        let sourceID = await MainActor.run { a.rootProject.id }
        XCTAssertEqual(copied.sourceProject, sourceID)
        let done = await b.pasteClips(copied, at: Time(seconds: 30))
        await MainActor.run {
            defer { a.close(); b.close() }
            XCTAssertTrue(done)
            XCTAssertEqual(b.project.problems(), [])
            for item in copied.mediaWithFiles {
                XCTAssertNotNil(b.rootProject.mediaItem(item.id))
                XCTAssertTrue(FileManager.default.fileExists(atPath: b.library.url(item).path), item.name)
            }
            XCTAssertEqual(b.project.videoTracks[0].clips.count, 6)
        }
    }

    func testSeveralSelectedClipsGroupDeleteAndDuplicate() async throws {
        let model = try await openDemo(makeStore())
        await MainActor.run {
            defer { model.close() }
            let v1 = model.project.videoTracks[0].clips, v2 = model.project.videoTracks[1].clips
            // Tap one, then Shift-tap another.
            model.select(v1[0].id)
            model.select(v2[0].id, extending: true)
            XCTAssertEqual(Set(model.selectedIDs), [v1[0].id, v2[0].id])
            XCTAssertEqual(model.selection, v2[0].id)
            XCTAssertTrue(model.canGroupSelection)
            XCTAssertTrue(model.perform(actionID: "edit.group"))
            XCTAssertTrue(model.selectionIsGrouped)
            // Tapping one clip of a group shows the whole group selected.
            model.select(v1[0].id)
            XCTAssertEqual(Set(model.selectedIDs), [v1[0].id, v2[0].id])
            // Duplicate: copies right after them.
            XCTAssertTrue(model.perform(actionID: "edit.duplicate"))
            XCTAssertEqual(model.undoName, "Duplicate")
            XCTAssertEqual(model.project.problems(), [])
            model.undo()
            // Delete takes the whole group.
            model.select(v2[0].id)
            XCTAssertTrue(model.perform(actionID: "edit.delete"))
            XCTAssertNil(model.project.clip(v1[0].id))
            XCTAssertNil(model.project.clip(v2[0].id))
            XCTAssertTrue(model.selectedIDs.isEmpty)
            model.undo()
            model.select(v1[0].id)
            XCTAssertTrue(model.perform(actionID: "edit.ungroup"))
            XCTAssertEqual(model.selectedIDs, [v1[0].id])
            // Select all, deselect.
            XCTAssertTrue(model.perform(actionID: "edit.selectAll"))
            XCTAssertEqual(model.selectedIDs.count, model.project.tracks.flatMap(\.clips).count)
            XCTAssertTrue(model.perform(actionID: "edit.deselect"))
            XCTAssertTrue(model.selectedIDs.isEmpty)
        }
    }

    func testPasteAttributes() async throws {
        let model = try await openDemo(makeStore())
        await MainActor.run {
            defer { model.close() }
            let v1 = model.project.videoTracks[0].clips
            model.select(v1[0].id)
            model.adjustSelection("Move") { $0.transform.x = 0.3; $0.color.exposure = 1 }
            XCTAssertTrue(model.copySelection(to: pasteboard))
            // The clipboard of this test isn't the general one: paste attributes from it through Core.
            guard let board = model.clipboardContents(from: pasteboard) else { return XCTFail("no clips") }
            XCTAssertTrue(board.attributesSet.isSuperset(of: [.motion, .color]))
            model.select(v1[1].id)
            model.select(v1[2].id, extending: true)
            let targets = model.selectedIDs
            XCTAssertEqual(Set(targets), [v1[1].id, v1[2].id])
            XCTAssertTrue(model.edit("Paste attributes") { try $0.pasteAttributes(.motion, from: board, to: targets) })
            XCTAssertEqual(model.project.clip(v1[1].id)?.transform.x, 0.3)
            XCTAssertEqual(model.project.clip(v1[2].id)?.transform.x, 0.3)
            XCTAssertEqual(model.project.clip(v1[2].id)?.color.exposure, 0)
            XCTAssertTrue(model.removeAttributes(.motion))
            XCTAssertEqual(model.project.clip(v1[1].id)?.transform.x, 0)
            XCTAssertEqual(model.undoName, "Remove attributes")
        }
    }

    func testClipsArePasteableTypes() {
        XCTAssertTrue(EditorModel.pasteableTypeIdentifiers.contains(ClipClipboard.typeIdentifier))
        XCTAssertEqual(UTType.destinovaClips.identifier, ClipClipboard.typeIdentifier)
    }
}
