import EditorCore
import XCTest
@testable import Editor

final class SceneReadTests: XCTestCase {
    func testCutOnFirstNewFrameOfLongHeldCaptureIsNotLost() {
        let range = TimeRange(start: Time(seconds: 1), end: Time(seconds: 5))
        let boundary = Time(seconds: 3.125)
        var builder = SceneSignalBuilder(mediaID: UUID(), range: range)
        XCTAssertNil(SceneRead.sampleTime(.zero, duration: range.start, in: range))
        XCTAssertNil(SceneRead.sampleTime(range.end, duration: FrameRate.fps30.frame, in: range))
        if let start = SceneRead.sampleTime(.zero, duration: boundary, in: range) {
            builder.add(time: start, histogram: [1, 0])
        }
        for frame in 0..<30 {
            let time = boundary + FrameRate.fps30.time(ofFrame: Int64(frame))
            builder.add(time: time, histogram: [0, 1])
        }
        let signal = builder.finish()
        XCTAssertEqual(signal.times.first, range.start)
        XCTAssertEqual(signal.cuts().map(\.time), [boundary])
    }

    func testCannotSplitReplacedOrRetimedClipWithOriginalCuts() throws {
        var project = Project(name: "Shots")
        let item = MediaItem(name: "Replay", kind: .video, fileName: "A.mov", duration: Time(seconds: 120),
                             width: 1920, height: 1080, frameRate: .fps60, hasAudio: true)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let request = SceneRead(sequence: [], clip: clip, item: item)
        XCTAssertTrue(request.matches(project, sequence: []))
        XCTAssertFalse(request.matches(project, sequence: [UUID()]))
        let index = try XCTUnwrap(project.locate(clip.id))
        project.tracks[index.track].clips[0].reversed = true
        XCTAssertFalse(request.matches(project, sequence: []))
        project.tracks[index.track].clips[0].reversed = false
        project.media[0].fileName = "B.mov"
        XCTAssertFalse(request.matches(project, sequence: []))
    }

    @MainActor
    func testCancellationInterruptsWaitWhileDragRemainsActive() async {
        let task = Task { @MainActor in
            await SceneRead.ready(dragging: { true }, stopped: { false })
        }
        await Task.yield()
        task.cancel()
        let completed = await task.value
        XCTAssertFalse(completed)
        let stopped = await SceneRead.ready(dragging: { true }, stopped: { true })
        XCTAssertFalse(stopped)
        let finished = await SceneRead.ready(dragging: { false }, stopped: { false })
        XCTAssertTrue(finished)
    }
}
