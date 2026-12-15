import EditorCore
import XCTest
@testable import Editor

final class TimelineSoundReviewTests: XCTestCase {
    @MainActor
    func testReviewedSyncRejectsAmbiguousAndStaleResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try await SampleMedia.makeDemoProject(in: store)
        let reference = try XCTUnwrap(project.audioTracks.first?.clips.first)
        let other = Clip(mediaID: reference.mediaID, start: Time(seconds: 1), duration: Time(seconds: 2))
        project.tracks.append(Track(kind: .audio, name: "Guide", clips: [other]))
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer { model.close() }
        let snapshot = model.project
        var match = AudioSyncResult(offset: .zero, confidence: 0.1, correlation: 0.5)
        XCTAssertFalse(model.applyReviewedSync(match, clip: other.id, reference: reference.id, snapshot: snapshot))
        match.confidence = 0.95
        XCTAssertTrue(model.applyReviewedSync(match, clip: other.id, reference: reference.id, snapshot: snapshot))
        XCTAssertEqual(model.project.clip(other.id)?.start, Time.zero)
        match.offset = Time(seconds: 2)
        XCTAssertFalse(model.applyReviewedSync(match, clip: other.id, reference: reference.id, snapshot: snapshot))
        model.undo()
        XCTAssertEqual(model.project.clip(other.id)?.start, other.start)
        XCTAssertTrue(model.project.problems().isEmpty)
    }
}
