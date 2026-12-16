import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialogueTrackingVisionTests: XCTestCase {
    func testSyntheticFlatPictureKeepsBottomAndNeverCommitsAfterReplacementOrCancel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("empty.mov")
        try await SampleMedia.makeVideo(at: file, width: 320, height: 180, seconds: 1, color: SampleMedia.demoBlue, marker: false)
        let item = MediaItem(name: "Empty", kind: .video, fileName: file.lastPathComponent, duration: Time(seconds: 1),
                             width: 320, height: 180, frameRate: .fps30)
        var p = Project(name: "Dialogue")
        p.media = [item]
        p.tracks[0].clips = [Clip(mediaID: item.id, start: .zero, duration: item.duration)]
        let line = TimedCaption(text: "OH", range: TimeRange(start: Time(seconds: 0.3), duration: Time(seconds: 0.4)))
        let repeatLine = TimedCaption(text: "HEY", range: TimeRange(start: Time(seconds: 1.3), duration: line.range.duration))
        p.tracks[0].clips.append(Clip(mediaID: item.id, start: item.duration, duration: item.duration))
        let id = try p.addCaptions(timed: [line, repeatLine], style: CaptionStyle(verticalPosition: 0.30))
        let library = MediaLibrary(folder: folder)
        await library.open([item])
        let project = p
        let output = try await DialogueTracking.follow(project: project, trackID: id, library: library)
        XCTAssertGreaterThan(output.samples, 0)
        let plan = try DialogueTracking.plan(project, trackID: id)
        XCTAssertEqual(output.samples, Set(plan.probes.compactMap(\.source)).count)
        XCTAssertLessThan(output.samples, plan.probes.count)
        XCTAssertEqual(output.total, 2)
        XCTAssertEqual(output.followed, 0)
        XCTAssertEqual(output.project, project)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DialogueTracking.follow(project: project, trackID: id, library: library)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled pass must not return a project")
        } catch is CancellationError {}
        do {
            _ = try await DialogueTracking.follow(project: project, trackID: id, library: library) { fraction in
                if fraction == 0 { try? Data([1, 2, 3]).write(to: file, options: .atomic) }
            }
            XCTFail("A replacement during analysis must invalidate the prepared project")
        } catch DialogueTracking.Failure.changed {}
    }
}
