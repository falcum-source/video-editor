import EditorCore
import XCTest
@testable import Editor

final class SourceReplacementTests: XCTestCase {
    @MainActor
    func testSourceMarkFrameAndNestedReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try await SampleMedia.makeDemoProject(in: store)
        let clips = try XCTUnwrap(project.videoTracks.first).clips
        let red = clips[0], green = clips[1]
        try project.trimEnd(red.id, to: Time(seconds: 1))
        try project.setSourceIn(green.mediaID, Time(seconds: 0.5))
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer { model.close() }
        model.selection = red.id
        XCTAssertTrue(model.canReplaceClip(red.id, with: green.mediaID))
        XCTAssertTrue(model.replaceClip(red.id, with: green.mediaID))
        XCTAssertEqual(model.selectedClip?.sourceStart, Time(seconds: 0.5))
        model.undo()
        model.player.seek(to: Time(seconds: 0.5))
        XCTAssertTrue(model.replaceClipMatchingFrame(red.id, with: green.mediaID, sourceTime: Time(seconds: 1.5)))
        XCTAssertEqual(model.project.clip(red.id)?.sourceStart, Time(seconds: 1))
        XCTAssertEqual(model.project.clip(red.id)?.duration, Time(seconds: 1))
        model.undo()

        XCTAssertTrue(model.nestSelection([red.id]))
        let result = try XCTUnwrap(model.replaceMediaEverywhere(red.mediaID, with: green.mediaID))
        XCTAssertTrue(result.replaced.contains(red.id))
        XCTAssertTrue(result.skipped.isEmpty)
        let sequence = try XCTUnwrap(model.rootProject.nested.first)
        XCTAssertEqual(sequence.tracks.first?.clips.first?.mediaID, green.mediaID)
        model.undo()
        XCTAssertEqual(model.rootProject.nested.first?.tracks.first?.clips.first?.mediaID, red.mediaID)
        XCTAssertTrue(model.rootProject.problems().isEmpty)
    }
}
