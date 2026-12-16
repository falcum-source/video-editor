import EditorCore
import XCTest
@testable import Editor

final class KeyframeTrackTests: XCTestCase {
    func testTimeListAndArrowsRespectReversedTrimAndSpeed() {
        let project = Project(name: "Reverse")
        let rate = project.settings.frameRate
        let start = rate.frame.scaled(by: 100)
        let length = rate.frame.scaled(by: 30)
        var clip = Clip(mediaID: UUID(), start: start, duration: length, sourceStart: length, speed: 2)
        clip.reversed = true
        clip.keyframes.opacity = [0, 1, 2, 3, 4].map { Keyframe(time: length.scaled(by: $0), value: 1) }
        var mask = Mask(shape: .ellipse)
        mask.feather.keyframes = [Keyframe(time: length + length.scaled(by: 0.4), value: 20)]
        clip.masks = [mask]

        let times = KeyframeTrack.destinations(KeyframeTrack.positions(in: clip), in: clip, rate: rate)
        let middle = start + length.scaled(by: 0.5)
        XCTAssertEqual(times, [start, middle, start + length.scaled(by: 0.8), clip.end])
        let track = KeyframeTrack.property(.opacity)
        let keys = track.neighbours(in: clip, at: middle, project: project)
        XCTAssertEqual(keys.previous, start)
        XCTAssertEqual(keys.current?.time, length.scaled(by: 2))
        XCTAssertEqual(keys.next, clip.end)
        XCTAssertNil(track.neighbours(in: clip, at: start, project: project).previous)
        XCTAssertNil(track.neighbours(in: clip, at: clip.end, project: project).next)
    }

    func testColorTracksShareTimelineMarkersButStepOnlyTheirOwnKeys() {
        let project = Project(name: "Grade")
        let frame = project.settings.frameRate.frame
        let length = frame.scaled(by: 60)
        var clip = Clip(mediaID: UUID(), start: length, duration: length, sourceStart: length, speed: 2)
        clip.reversed = true
        let middle = clip.start + frame.scaled(by: 30)
        let other = clip.start + frame.scaled(by: 15)
        clip.color.keyframes[.exposure] = [
            Keyframe(time: .zero, value: -3),  // hidden by the trim
            Keyframe(time: length, value: -2),
            Keyframe(time: length.scaled(by: 2), value: 1),
            Keyframe(time: length.scaled(by: 3), value: 2)
        ]
        clip.color.keyframes[.vignetteAmount] = [
            Keyframe(time: clip.sourceTime(at: other), value: 0.7),
            Keyframe(time: clip.sourceTime(at: middle), value: 0.3)
        ].sorted { $0.time < $1.time }

        XCTAssertEqual(KeyframeTrack.positions(in: clip).sorted(), [clip.start, other, middle, clip.end])
        let exposure = KeyframeTrack.color(.exposure)
        let neighbours = exposure.neighbours(in: clip, at: middle, project: project)
        XCTAssertEqual(neighbours.previous, clip.start)
        XCTAssertEqual(neighbours.current?.value, 1)
        XCTAssertEqual(neighbours.next, clip.end)
        XCTAssertNil(exposure.neighbours(in: clip, at: clip.end, project: project).next)
        XCTAssertEqual(exposure.value(in: clip, at: clip.start), 2)
        XCTAssertEqual(exposure.value(in: clip, at: clip.end), -2)
        XCTAssertEqual(KeyframeTrack.color(.vignetteAmount).value(in: clip, at: other), 0.7)
        for parameter in ColorParameter.allCases {
            let track = KeyframeTrack.color(parameter)
            XCTAssertEqual(track.graphProperty, .color(parameter))
            XCTAssertEqual(track.keys(in: clip), clip.color.keyframes[parameter] ?? [])
        }
    }

    func testDestinationsDeduplicateFramesAndExcludeHiddenKeysBeforeSnapping() {
        let rate = Project(name: "Grid").settings.frameRate
        let clip = Clip(mediaID: UUID(), start: rate.frame, duration: rate.frame.scaled(by: 12))
        let tiny = Time(flicks: 1)
        let times = [clip.end + tiny, clip.start + tiny, clip.start - tiny, clip.start, clip.start + rate.frame]
        XCTAssertEqual(KeyframeTrack.destinations(times, in: clip, rate: rate), [clip.start, clip.start + rate.frame])
    }

    func testPositionYReadsSharedPathTiming() {
        let project = Project(name: "Path")
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        clip.keyframes.motionPath = MotionPathSettings()
        clip.keyframes.x = [Keyframe(time: .zero, value: 0.1, easing: .easeIn)]
        clip.keyframes.y = [Keyframe(time: .zero, value: 0.2)]
        let y = KeyframeTrack.property(.y)
        XCTAssertEqual(y.neighbours(in: clip, at: .zero, project: project).current?.easing, .easeIn)
        XCTAssertEqual(y.keys(in: clip).first?.value, 0.2)
    }

    func testTrimmedSlowKeysAgreeAcrossArrowsListTimelineAndGraph() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .ntsc60] {
            var project = Project(name: "Short graph")
            project.settings.frameRate = rate
            for reversed in [false, true] {
                for frames in 1...40 {
                    var clip = Clip(mediaID: UUID(), start: rate.time(ofFrame: 7),
                                    duration: rate.time(ofFrame: Int64(frames)), sourceStart: Time(seconds: 1), speed: 0.1234)
                    clip.reversed = reversed
                    let endpoint = Keyframe(time: clip.sourceTime(at: clip.end), value: 0.4)
                    let outside = Keyframe(time: endpoint.time + Time(flicks: reversed ? -1 : 1), value: 0.7)
                    clip.keyframes.opacity = [endpoint, outside].sorted { $0.time < $1.time }
                    let track = KeyframeTrack.property(.opacity)
                    let times = track.keys(in: clip).compactMap { KeyframeTrack.position($0, in: clip) }
                    let graphTime = KeyframeGraphWindow.position(clip.timelineTime(atSource: endpoint.time),
                        source: endpoint.time, clip: clip, rate: rate)
                    XCTAssertEqual(graphTime, clip.end)
                    XCTAssertEqual(KeyframeTrack.destinations(times, in: clip, rate: rate), [graphTime])
                    XCTAssertEqual(KeyframeTrack.destinations(KeyframeTrack.positions(in: clip), in: clip, rate: rate), [graphTime])
                    XCTAssertEqual(track.neighbours(in: clip, at: clip.start, project: project).next, graphTime)
                }
            }
        }
    }
}
