import EditorCore
import XCTest
@testable import Editor

final class PlainPlaybackTests: XCTestCase {
    func testFullGameCaptureStaysCoveredAcrossCaptionsAndMicEdits() throws {
        var project = Project(name: "Replay")
        let duration = Time(seconds: 7200)
        var item = MediaItem(name: "Capture", kind: .video, fileName: "game.mov", duration: duration,
                             width: 3840, height: 2160, frameRate: FrameRate(120, 1), hasAudio: true)
        item.audioStreams = (0..<3).map { .init(index: $0, trackID: 2 + $0, channels: 2) }
        project.media = [item]
        let base = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let overlay = project.addTrack(.video)
        _ = try project.insertTitle(TitleContent(text: "Play"), inTrack: overlay, at: Time(seconds: 3))
        for mic in project.audioTracks { try project.setTrackVolume(mic.id, to: 0.75) }
        let segments = RenderPlan.videoSegments(project)
        XCTAssertGreaterThan(segments.count, 1)
        XCTAssertTrue(PlainPlayback.covers(segments, duration: duration, video: base.id))
        XCTAssertFalse(PlainPlayback.covers(segments, duration: duration, video: nil))
        XCTAssertFalse(PlainPlayback.covers(segments, duration: duration + Time(flicks: 1), video: base.id))
        for i in segments.indices {
            var gap = segments
            gap[i].layers.removeAll { $0.clip.id == base.id }
            XCTAssertFalse(PlainPlayback.covers(gap, duration: duration, video: base.id))
            gap = segments
            gap.remove(at: i)
            XCTAssertFalse(PlainPlayback.covers(gap, duration: duration, video: base.id))
        }
        try project.trimStart(base.id, to: Time(seconds: 1))
        XCTAssertFalse(PlainPlayback.covers(RenderPlan.videoSegments(project), duration: duration, video: base.id))
    }

    func testPlainDrawingDependsOnPlacementAndHDRButNotGain() throws {
        let source = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 90))
        func plan(_ change: (inout Clip) -> Void) -> PlainPlayback? {
            var clip = source
            change(&clip)
            return PlainPlayback(clip, track: 1, orientation: 1, original: 2)
        }
        let base = try XCTUnwrap(plan { _ in })
        XCTAssertEqual(plan { $0.volume = 0.65 }, base)
        XCTAssertEqual(plan { $0.keyframes.volume = [Keyframe(time: .zero, value: 0.3)] }, base)
        XCTAssertNotEqual(plan { $0.transform.fit = .stretch }, base)
        XCTAssertNotEqual(plan { $0.toneMapping = .automatic }, base)
        XCTAssertNotEqual(PlainPlayback(source, track: 2, orientation: 1, original: 2), base)
        XCTAssertNotEqual(PlainPlayback(source, track: 1, orientation: 6, original: 2), base)
        XCTAssertNotEqual(PlainPlayback(source, track: 1, orientation: 1, original: 1), base)
        XCTAssertNil(plan { $0.color.exposure = 0.1 })
        XCTAssertNil(plan { $0.keyframes.x = [Keyframe(time: .zero, value: 0)] })
        XCTAssertNil(plan { $0.keyframes.opacity = [Keyframe(time: .zero, value: 1)] })
        XCTAssertNil(plan { $0.masks = [Mask(shape: .ellipse)] })
        XCTAssertNil(plan { $0.fadeOut = Time(seconds: 1) })
        XCTAssertNil(plan { $0.transform.rotation = 10 })
        XCTAssertNil(plan { $0.opacity = 0.998 })
    }

    func testStackedVideoKeepsOnlyIdenticalEnabledAnimationAcrossMixEdits() {
        var glow = Effect(kind: .radiantGlow)
        glow.parameters["exposure"]?.keyframes = [
            Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 600), value: 1)
        ]
        var bypassed = Effect(kind: .radiantGlow)
        bypassed.enabled = false
        let source = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 7200),
                          effects: [glow, bypassed, Effect(kind: .crop)])
        func same(_ change: (inout Clip) -> Void) -> Bool {
            var next = source
            change(&next)
            return PlainPlayback.sameVideoSettings(source, next)
        }
        XCTAssertTrue(same { $0.volume = 0.1 })
        XCTAssertTrue(same { $0.keyframes.volume = [Keyframe(time: .zero, value: 0.2)] })
        XCTAssertTrue(same { $0.effects[1].parameters["threshold"]?.value = 0.9 })
        XCTAssertTrue(same { $0.effects.remove(at: 1) })
        XCTAssertFalse(same { $0.effects[1].enabled = true })
        XCTAssertFalse(same { $0.effects.swapAt(0, 2) })
        XCTAssertFalse(same { $0.effects[0].parameters["exposure"]?.keyframes[1].value = 2 })
        XCTAssertFalse(same { $0.keyframes.opacity = [Keyframe(time: .zero, value: 0.1)] })
        XCTAssertFalse(same { $0.toneMapping = .highlights })
        XCTAssertFalse(same { $0.color.exposure = 0.1 })
        XCTAssertFalse(same { $0.sourceStart = Time(seconds: 1) })
        XCTAssertFalse(same { $0.reversed = true })
        XCTAssertFalse(same { $0.masks.append(Mask(shape: .ellipse)) })
    }
}
