import EditorCore
import XCTest
@testable import Editor

final class LivePreviewBuildTests: XCTestCase {
    private func shot(_ opacity: Double) -> Project {
        var project = Project(name: "Replay")
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 10))
        clip.opacity = opacity
        project.tracks[0].clips = [clip]
        return project
    }

    func testUnswappableLayoutDoesNotContinuouslyRebuild() throws {
        var jobs = LivePreviewBuild()
        let shown = shot(1)
        var target = shown
        target.tracks[0].clips[0].opacity = 0.3
        let token = try XCTUnwrap(jobs.begin())
        XCTAssertNil(jobs.begin())
        let next = jobs.finish(token, dragging: true, shown: shown, target: target, current: target)
        XCTAssertTrue(next.apply)
        XCTAssertFalse(next.follow)
        XCTAssertFalse(jobs.busy)
    }

    func testMarkingAndFilingDoNotChangePlaybackOrResurrectAnOldDrag() throws {
        let movie = MediaItem(name: "Scene", kind: .video, fileName: "scene.mp4", duration: Time(seconds: 4))
        var original = Project(name: "Cut")
        original.media = [movie]
        _ = try original.append(media: movie.id, toTrack: original.videoTracks[0].id)
        var marked = original
        marked.name = "Selects"
        _ = marked.addMarker(at: Time(seconds: 1))
        marked.setInPoint(Time(seconds: 1))
        marked.setOutPoint(Time(seconds: 3))
        try marked.setSourceIn(movie.id, Time(seconds: 1))
        _ = try marked.addBin(name: "Scene 1")
        XCTAssertNotEqual(marked, original)
        XCTAssertTrue(LivePreviewBuild.samePlaybackInputs(original, marked))
        XCTAssertTrue(LivePreviewBuild.samePlaybackInputs(marked, original))
        XCTAssertEqual(RenderPlan.videoSegments(original), RenderPlan.videoSegments(marked))

        // An older file can contain an explicit empty panel instead of omitting the key.
        let data = try ProjectFile.encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["panel"] = [String: Any]()
        let empty = try ProjectFile.decode(JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(LivePreviewBuild.samePlaybackInputs(empty, empty))
        XCTAssertTrue(LivePreviewBuild.samePlaybackInputs(marked, empty))

        for change: (inout Project) -> Void in [
            { $0.tracks[0].clips[0].opacity = 0.3 }, { $0.tracks[0].muted = true },
            { $0.media[0].fileName = "other.mp4" }, { $0.masterVolume = 0.5 },
            { $0.settings.width = 720 }, { $0.id = UUID() }
        ] {
            var edit = marked
            change(&edit)
            XCTAssertFalse(LivePreviewBuild.samePlaybackInputs(original, edit))
            var jobs = LivePreviewBuild()
            let token = try XCTUnwrap(jobs.begin())
            let result = jobs.finish(token, dragging: true, shown: original, target: edit, current: marked)
            XCTAssertFalse(result.apply || result.follow)
        }
    }

    func testCancelledDragCannotOverwritePlaybackOrLoseNextDrag() throws {
        var jobs = LivePreviewBuild()
        let shown = shot(1)
        var target = shown
        target.tracks[0].clips[0].opacity = 0.3
        var current = target
        current.tracks[0].clips[0].opacity = 0.6
        for dragging in [false, true] {
            let token = try XCTUnwrap(jobs.begin())
            jobs.invalidate()
            XCTAssertNil(jobs.begin())
            let stale = jobs.finish(token, dragging: dragging, shown: shown, target: target, current: current)
            XCTAssertFalse(stale.apply)
            XCTAssertEqual(stale.follow, dragging)
        }
        let token = try XCTUnwrap(jobs.begin())
        let moved = jobs.finish(token, dragging: true, shown: shown, target: target, current: current)
        XCTAssertTrue(moved.apply && moved.follow)
        let last = try XCTUnwrap(jobs.begin())
        let reset = jobs.finish(last, dragging: true, shown: shown, target: target, current: shown)
        XCTAssertFalse(reset.apply || reset.follow)
    }

    func testLargeTimelineAllowsVisualEditsButDefersChangedMediaTiming() {
        var project = shot(1)
        project.tracks[0].clips = (0..<1000).map {
            Clip(mediaID: UUID(), start: Time(seconds: Double($0)), duration: Time(seconds: 1))
        }
        var changed = project
        changed.tracks[0].clips[999].opacity = 0.5
        XCTAssertTrue(LivePreviewBuild.sameTiming(project, changed))
        for change: (inout Clip) -> Void in [
            { $0.reversed = true }, { $0.speed = 2 }, { $0.freeze = true }, { $0.audioStream = 1 },
            { $0.volume = 0 }, { $0.muted = true }, { $0.isEnabled = false },
            { $0.start = .zero }, { $0.sourceStart = FrameRate.fps30.frame }
        ] {
            var candidate = changed
            change(&candidate.tracks[0].clips[999])
            XCTAssertFalse(LivePreviewBuild.sameTiming(project, candidate))
        }
    }
}
