import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class PreviewStopPlayerTests: XCTestCase {
    @MainActor
    func testStoppedClockAndLatestSeekSurviveReplacementAndOldCallbacks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let file = root.appendingPathComponent("capture.mp4")
        try await SampleMedia.makeVideo(at: file, width: 320, height: 180, seconds: 3, fps: 30, color: SampleMedia.demoRed)
        let item = try await library.importFile(at: file)
        var project = Project(name: "Capture", settings: ProjectSettings(width: 320, height: 180, frameRate: .fps30))
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, media: .originals(library)))
        let engine = PlayerEngine(previewQuality: .full)
        engine.load(built)
        defer { engine.load(nil) }
        let previous = try XCTUnwrap(engine.player.currentItem)
        engine.play()
        for _ in 0..<600 {
            if engine.time > engine.frame { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(engine.isPlaying)
        // The player's clock can advance after the last display tick.
        engine.pause()
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.clock.time.seconds, previous.currentTime().seconds, accuracy: 0.002)

        // The replacement must retain the newest requested time, not
        // the previous decoder's position, before any completions run.
        let selected = Time(seconds: 1.5)
        engine.scrub(to: Time(seconds: 1))
        engine.scrub(to: selected)
        engine.play()
        engine.load(built)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: previous)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.time, selected)
        XCTAssertFalse(previous === engine.player.currentItem)
        engine.pause()
        for _ in 0..<600 {
            if abs(engine.player.currentTime().seconds - selected.seconds) < 0.01 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(engine.clock.time, selected)
        XCTAssertEqual(engine.player.currentTime().seconds, selected.seconds, accuracy: 0.01)
        XCTAssertEqual(engine.player.rate, 0)
    }
}
