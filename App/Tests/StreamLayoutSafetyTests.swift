import EditorCore
import XCTest
@testable import Editor

final class StreamLayoutSafetyTests: XCTestCase {
    private func session(_ layout: AudioStreamLayout) throws -> (Project, UUID) {
        var p = Project(name: "Game")
        var item = MediaItem(name: "Recording", kind: .video, fileName: "session.mov", duration: Time(seconds: 8),
                             width: 1920, height: 1080, frameRate: .fps30, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        p.media = [item]
        let picture = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero, streams: layout)
        return (p, picture.id)
    }

    private func change(_ project: inout Project, id: UUID, layout: AudioStreamLayout) throws {
        let before = project
        let audio = before.linkedClips(of: id).filter { before.playsOwnSound($0) }
        let targets: [UUID]
        switch layout {
        case .separate: targets = try project.separateAudioStreams(id).map(\.id)
        case .merged: targets = [try project.mergeAudioStreams(id).id]
        }
        try StreamLayoutSafety.check(audio, targets: targets, from: before, in: &project)
    }

    func testSeparatePreservesClipMuteAndDoesNotAlterSoloRouting() throws {
        var (p, picture) = try session(.merged)
        p.tracks[1].clips[0].muted = true
        var raw = p
        XCTAssertTrue(try raw.separateAudioStreams(picture).contains { !$0.muted })
        try change(&p, id: picture, layout: .separate)
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).map(\.muted), [true, true])
        XCTAssertTrue(p.problems().isEmpty)
        try change(&p, id: picture, layout: .merged)
        p.tracks[1].clips[0].muted = false
        p.tracks[1].solo = true
        XCTAssertThrowsError(try change(&p, id: picture, layout: .separate)) {
            XCTAssertEqual($0 as? StreamLayoutSafety, .silentDestination)
        }
    }

    func testMixedMuteRefusesOneUndoableMerge() throws {
        var (p, picture) = try session(.separate)
        for clipMute in [true, false] {
            p.tracks[2].clips[0].muted = clipMute
            p.tracks[2].muted = !clipMute
            var history = History(p)
            XCTAssertThrowsError(try history.perform("Merge") { try self.change(&$0, id: picture, layout: .merged) }) {
                XCTAssertEqual($0 as? StreamLayoutSafety, .incompatible)
            }
            XCTAssertEqual(history.project, p)
        }
    }

    func testDetachedJAndLCutsDoNotDoubleTheMic() throws {
        for atStart in [false, true] {
            var (p, _) = try session(.separate)
            let game = p.audioTracks[0].clips[0].id
            try p.trimEdgeAlone(game, atStart: atStart, to: Time(seconds: atStart ? 1 : 7))
            XCTAssertTrue(p.videoTracks[0].clips[0].muted)
            XCTAssertNil(p.clip(game)?.linkID)
            for layout in AudioStreamLayout.allCases {
                var history = History(p)
                XCTAssertThrowsError(try history.perform("Change") { try self.change(&$0, id: game, layout: layout) }) {
                    XCTAssertEqual($0 as? StreamLayoutSafety, .duplicate)
                }
                XCTAssertEqual(history.project, p)
            }
            // A separate occurrence later in the edit is fine.
            p.tracks[2].clips[0].start = Time(seconds: 10)
            try change(&p, id: game, layout: .merged)
            XCTAssertTrue(try XCTUnwrap(p.clip(game)).playsAllAudioStreams)
        }
    }
}
