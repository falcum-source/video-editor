import EditorCore
import XCTest
@testable import Editor

final class SourceEditTargetsTests: XCTestCase {
    private let rate = FrameRate.ntsc30
    private var span: TimeRange {
        TimeRange(start: rate.time(ofFrame: 10), end: rate.time(ofFrame: 70))
    }

    private func fixture(sound: Bool = true) -> Project {
        var p = Project(name: "Timeline", settings: ProjectSettings(frameRate: rate))
        p.media = [MediaItem(name: "Game", kind: .video, fileName: "game.mov", duration: rate.time(ofFrame: 120),
                             width: 1920, height: 1080, frameRate: rate, hasAudio: sound)]
        p.addTrack(.video)
        p.addTrack(.audio)
        return p
    }

    func testUnavailableTargetsNeverFallBackToOtherTracks() {
        var p = fixture()
        let id = p.media[0].id
        func rejected(_ video: UUID?, _ audio: UUID?) -> Bool {
            SourceEditTargets(video: video, audio: audio).warning(in: p, mediaID: id) != nil
        }
        let v = p.videoTracks[0].id
        let a = p.audioTracks[0].id
        XCTAssertTrue(rejected(nil, nil))
        XCTAssertTrue(rejected(v, UUID()))
        XCTAssertTrue(rejected(a, v))
        XCTAssertFalse(rejected(v, a))
        p.tracks[0].locked = true
        XCTAssertTrue(rejected(v, a))
        XCTAssertFalse(rejected(nil, a))
        let silent = fixture(sound: false)
        XCTAssertNotNil(SourceEditTargets(audio: silent.audioTracks[0].id)
            .warning(in: silent, mediaID: silent.media[0].id))
    }

    func testVideoOnlyInsertAndSoundOnlyOverwriteUseSecondTracks() throws {
        var p = fixture()
        let id = p.media[0].id
        for video in [true, false] {
            let targets = SourceEditTargets(video: video ? p.videoTracks[1].id : nil,
                                            audio: video ? nil : p.audioTracks[1].id)
            XCTAssertNil(targets.warning(in: p, mediaID: id))
            let result = try p.sourceEdit(item: id, marks: span, mode: video ? .insert : .overwrite, at: .zero,
                                          videoTrack: targets.video, audioTrack: targets.audio)
            XCTAssertEqual(result.count, 1)
            if video { XCTAssertTrue(result[0].muted) }
        }
        XCTAssertTrue(p.videoTracks[0].clips.isEmpty)
        XCTAssertTrue(p.audioTracks[0].clips.isEmpty)
        XCTAssertEqual(p.videoTracks[1].clips.count, 1)
        XCTAssertEqual(p.audioTracks[1].clips.count, 1)
    }

    func testFitRequiresBothTimelineMarksAndUsesExclusiveSourceEnd() throws {
        var p = fixture()
        let id = p.media[0].id
        p.setInPoint(rate.time(ofFrame: 30))
        XCTAssertNil(SourceEditTargets.fitSpeed(span, in: p))
        p.setOutPoint(rate.time(ofFrame: 60))
        XCTAssertEqual(SourceEditTargets.fitSpeed(span, in: p), 2)
        let result = try p.sourceEdit(item: id, marks: span, mode: .overwrite, at: .zero,
                                      videoTrack: nil, audioTrack: p.audioTracks[1].id, fitToFill: true)
        XCTAssertEqual(result[0].speed, 2)
        XCTAssertEqual(result[0].end, rate.time(ofFrame: 60))
        p.setOutPoint(rate.time(ofFrame: 31))
        XCTAssertFalse(Project.speedRange.contains(try XCTUnwrap(SourceEditTargets.fitSpeed(span, in: p))))
    }

    func testSourceMarksPersistAndSubclipCanBeExtendedWithoutChangingPlacedClip() throws {
        var p = fixture()
        let id = p.media[0].id
        try SourceEditTargets.save(span, mediaID: id, in: &p)
        p = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(p.sourceRange(of: id), span)
        let sub = try p.makeSubclip(of: id)
        let before = try p.sourceEdit(item: sub, mode: .insert, at: .zero, videoTrack: p.videoTracks[0].id, audioTrack: nil)
        let larger = TimeRange(start: .zero, end: rate.time(ofFrame: 110))
        XCTAssertFalse(SourceEditTargets.contains(larger, item: sub, in: p))
        try p.setSubclipRange(sub, larger)
        XCTAssertTrue(SourceEditTargets.contains(larger, item: sub, in: p))
        XCTAssertEqual(p.videoTracks[0].clips, before)
        XCTAssertEqual(p.sourceRange(of: id), span)
    }
}
