import EditorCore
import XCTest
@testable import Editor

final class StabilizationSourceTests: XCTestCase {
    func testReuseRequiresVerifiedRecordingButSavedSettingsRemainAvailable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mov")
        try Data([1]).write(to: source)
        let original = try XCTUnwrap(MediaFileIdentity.readOnWorker(source))
        let range = TimeRange(start: .zero, end: Time(seconds: 1))
        let id = UUID()
        let measured = MotionAnalysis(mediaID: id, sourceRange: range, aspect: 9.0 / 16,
                                      times: [.zero, FrameRate.fps30.frame], steps: [.identity, .identity])
        let library = StabilizationLibrary()
        try library.save(measured, in: folder, revision: original)
        XCTAssertEqual(library.analysis(of: id, covering: range, in: folder, revision: original)?.id, measured.id)
        XCTAssertNil(library.analysis(of: id, covering: range, in: folder, revision: nil))
        XCTAssertNil(library.analysis(of: id, covering: range, in: folder.appendingPathComponent("copy"),
                                      revision: original))
        try Data([2]).write(to: source, options: .atomic)
        let replacement = try XCTUnwrap(MediaFileIdentity.readOnWorker(source))
        XCTAssertNil(library.analysis(of: id, covering: range, in: folder, revision: replacement))
        XCTAssertEqual(library.analysis(measured.id)?.id, measured.id)
        let reopened = StabilizationLibrary()
        reopened.register(folder: folder)
        XCTAssertEqual(reopened.analysis(measured.id)?.id, measured.id)
        XCTAssertNil(reopened.analysis(of: id, covering: range, in: folder, revision: replacement))
    }

    @MainActor
    func testRelinkNoticeOnlyForMotionEdits() throws {
        var project = Project(name: "Relink")
        let item = MediaItem(name: "Clip", kind: .video, fileName: "Clip.mov", duration: Time(seconds: 2),
                             width: 1080, height: 1920, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        XCTAssertFalse(EditorModel.checkMotionAfterRelink(item.id, in: project))
        _ = try project.addMask(.ellipse, to: clip.id)
        XCTAssertTrue(EditorModel.checkMotionAfterRelink(item.id, in: project))
        XCTAssertFalse(EditorModel.checkMotionAfterRelink(UUID(), in: project))
    }
}
