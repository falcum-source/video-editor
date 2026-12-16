import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialoguePickVisionTests: XCTestCase {
    func testFlatFramesFreezeCancellationReopenAndReplacement() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("dialogue.mov")
        try await SampleMedia.makeVideo(at: file, width: 320, height: 180, seconds: 1, color: SampleMedia.demoBlue, marker: false)
        let item = MediaItem(name: "Blue", kind: .video, fileName: file.lastPathComponent, duration: Time(seconds: 1),
                             width: 320, height: 180, frameRate: .fps30)
        let library = MediaLibrary(folder: folder)
        await library.open([item])
        var project = Project(name: "Dialogue")
        project.media = [item]
        var clip = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        project.tracks[0].clips = [clip]
        let cursor = Time(seconds: 0.5)
        let box = PictureBox(centerX: 0.12, centerY: -0.05, width: 0.16, height: 0.20)
        let moving = try DialogueTracking.Pick(clip: clip, at: cursor, project: project, library: library)
        let none = try await moving.observations(for: [.init(caption: 0, time: cursor, target: clip)], box: box, library: library)
        XCTAssertEqual(none, [nil], "Uniform colour has no features to track")
        clip.freeze = true
        clip.sourceStart = cursor
        project.tracks[0].clips = [clip]
        let held = try DialogueTracking.Pick(clip: clip, at: cursor, project: project, library: library)
        let probes = [DialogueTracking.Probe(caption: 0, time: .zero, target: clip),
                      .init(caption: 0, time: cursor, target: clip),
                      .init(caption: 1, time: clip.end, target: nil)]
        let still = try await held.observations(for: probes, box: box, library: library)
        XCTAssertEqual(still, [box, box, nil], "An explicitly picked freeze needs no matching")
        // Use a separate playback session so cancellation never sends a
        // still-active library or editor to another isolation domain.
        let snapshot = project
        for duringRead in [false, true] {
            let cancelled = Task {
                let session = MediaLibrary(folder: folder)
                await session.open([item])
                let pick = try DialogueTracking.Pick(clip: held.clip, at: cursor, project: snapshot, library: session)
                if !duringRead { withUnsafeCurrentTask { $0?.cancel() } }
                return try await pick.observations(for: probes, box: box, library: session) { fraction in
                    if duringRead, fraction == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await cancelled.value
                XCTFail("Cancelled picks must not publish placement")
            } catch is CancellationError {}
        }
        let reopened = await library.prepare(item)
        library.install(reopened, for: item.id)
        do {
            _ = try await held.observations(for: probes, box: box, library: library)
            XCTFail("A pick is bound to the original load")
        } catch DialogueTracking.Failure.changed {}
        let fresh = try DialogueTracking.Pick(clip: clip, at: cursor, project: project, library: library)
        do {
            _ = try await fresh.observations(for: probes, box: box, library: library) { fraction in
                if fraction == 0 { try? Data([1]).write(to: file, options: .atomic) }
            }
            XCTFail("A replacement between tracking and publication must discard the path")
        } catch DialogueTracking.Failure.changed {}
    }
}
