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
        XCTAssertTrue(output.sources.isEmpty)
        try await output.validate(in: library)
        // A supplied path is on the sequence clock. Repeated use of the
        // same video must not borrow the first line's box or rerun Vision.
        var named = project
        for i in named.tracks[plan.track].clips.indices {
            let clip = named.tracks[plan.track].clips[i]
            let title = try XCTUnwrap(clip.title)
            named.tracks[plan.track].clips[i].title?.words = [
                TitleWord(text: title.text, start: .zero, duration: clip.duration, speaker: 0)
            ]
        }
        let box = PictureBox(centerX: 0.18, centerY: 0, width: 0.1, height: 0.2)
        let path = TrackedPath(plan.probes.filter { $0.caption == 0 }.map {
            TrackSample(time: $0.time, box: box)
        })
        let style = CaptionStyle(speakerStyles: [CaptionSpeakerStyle(speaker: 0, followPath: path)], followSpeaker: true)
        let saved = try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(style))
        let pinned = try await DialogueTracking.follow(project: named, trackID: id, library: library, style: saved)
        XCTAssertEqual(pinned.samples, 0)
        XCTAssertEqual(pinned.followed, 1)
        XCTAssertFalse(pinned.project.tracks[plan.track].clips[0].keyframes.x.isEmpty)
        XCTAssertEqual(pinned.project.tracks[plan.track].clips[1], named.tracks[plan.track].clips[1])

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DialogueTracking.follow(project: project, trackID: id, library: library)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled pass must not return a project")
        } catch is CancellationError {}

        // Simulate a completed match waiting for a drag to finish. Keep a
        // real source stamp without requiring a particular face detector.
        func pending() throws -> DialogueTracking.Result {
            let entry = try XCTUnwrap(library.entry(item.id))
            let source = DialogueTracking.Source(id: item.id, loadID: entry.loadID,
                                                 revision: try XCTUnwrap(entry.fileIdentity))
            return DialogueTracking.Result(project: project, followed: 1, total: 2, samples: 3,
                                           limited: false, sources: [source])
        }
        let beforeOpen = try pending()
        try await beforeOpen.validate(in: library)
        let another = await library.prepare(item)
        library.install(another, for: item.id)
        do {
            try await beforeOpen.validate(in: library)
            XCTFail("Reopening the same URL must invalidate a pending placement")
        } catch DialogueTracking.Failure.changed {}
        let beforeSwap = try pending()
        try await beforeSwap.validate(in: library)
        do {
            _ = try await DialogueTracking.follow(project: project, trackID: id, library: library) { fraction in
                if fraction == 0 { try? Data([1, 2, 3]).write(to: file, options: .atomic) }
            }
            XCTFail("A replacement during analysis must invalidate the prepared project")
        } catch DialogueTracking.Failure.changed {}
        do {
            try await beforeSwap.validate(in: library)
            XCTFail("The old library entry must not hide an on-disk replacement")
        } catch DialogueTracking.Failure.changed {}
        // A bottom-centre fallback created no source-dependent keys.
        try await output.validate(in: library)
    }
}
