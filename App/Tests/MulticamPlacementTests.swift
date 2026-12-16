import EditorCore
import XCTest
@testable import Editor

final class MulticamPlacementTests: XCTestCase {
    @MainActor
    func testPlaceAtPlayheadKeepsExistingFootageAndAllowsImmediateSwitching() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Concert")
        let a = MediaItem(name: "Wide", kind: .video, fileName: "wide.mov", duration: Time(seconds: 3))
        let b = MediaItem(name: "Close", kind: .video, fileName: "close.mov", duration: Time(seconds: 3))
        let sound = MediaItem(name: "Recorder", kind: .audio, fileName: "rec.wav", duration: Time(seconds: 9), hasAudio: true)
        project.media = [a, b, sound]
        let first = try project.insert(media: a.id, inTrack: project.videoTracks[0].id, at: .zero)
        let audio = try project.insert(media: sound.id, inTrack: project.audioTracks[0].id, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer { model.close() }
        let sequence = try XCTUnwrap(model.createMulticam([a.id, b.id, sound.id]))
        let before = model.project
        XCTAssertTrue(model.placeMulticamAtPlayhead(sequence))
        let take = try XCTUnwrap(model.multicamClipAtPlayhead)
        XCTAssertEqual(take.mediaID, sequence)
        XCTAssertEqual(take.start, .zero)
        XCTAssertEqual(model.project.clip(first.id), first)
        XCTAssertEqual(model.project.clip(audio.id), audio)
        XCTAssertTrue(model.switchAngle(1))
        XCTAssertEqual(model.multicamClipAtPlayhead?.multicamAngle, 1)
        model.undo()
        model.undo()
        XCTAssertEqual(model.project, before)
    }
}
