import Foundation
import EditorCore
import XCTest

final class NestedTransitionMixTests: XCTestCase {
    private func fades(_ p: Project, media: UUID, outgoing: Bool) -> [TimeRange] {
        let flat = p.flattenedForPlayback()
        var windows = [TimeRange]()
        for (t, track) in flat.tracks.enumerated() where !flat.mixPaths(for: track).isEmpty {
            for fade in flat.playedTransitions(trackIndex: t) {
                let clip = outgoing ? fade.outgoing : fade.incoming
                if clip.mediaID == media, !clip.muted, clip.isEnabled, flat.playsOwnSound(clip) {
                    windows.append(fade.window)
                }
            }
        }
        return windows
    }

    func testOwnAudioKeepsFadeWhenNeighborIsSilentOrLinked() throws {
        for kind in ["title", "muted", "linked", "other"] {
            var p = Project(name: "Transition handles")
            let game = MediaItem(name: "Game", kind: .video, fileName: "game.mov", duration: Time(seconds: 2), hasAudio: true)
            let cam = MediaItem(name: "Cam", kind: .video, fileName: "cam.mov", duration: Time(seconds: 2), hasAudio: true)
            p.media = [game, cam]
            let v = p.videoTracks[0].id
            let cut = Time(seconds: 1.5)
            let first = try p.insert(media: game.id, inTrack: v, at: .zero, linkSound: false)
            try p.trimEnd(first.id, to: cut)
            let next: Clip
            if kind == "title" {
                next = try p.insertTitle(TitleContent(text: "End"), inTrack: v, at: cut)
            } else {
                next = try p.insert(media: cam.id, inTrack: v, at: cut, linkSound: kind == "linked")
                if kind == "muted" {
                    let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == v })
                    p.tracks[t].clips[1].muted = true
                }
            }
            try p.setTransition(next.id, Transition())
            let before = fades(p, media: game.id, outgoing: true)
            XCTAssertGreaterThan(try XCTUnwrap(before.first).end, cut)
            _ = try p.nest(clipIDs: [first.id, next.id])
            XCTAssertEqual(fades(p, media: game.id, outgoing: true), before, kind)
        }
    }

    func testTrimmedIncomingOwnAudioKeepsItsLeadWhenOutgoingIsMuted() throws {
        var p = Project(name: "Transition lead")
        let cam = MediaItem(name: "Cam", kind: .video, fileName: "cam.mov", duration: Time(seconds: 2), hasAudio: true)
        p.media = [cam]
        let v = p.videoTracks[0].id
        let first = try p.insert(media: cam.id, inTrack: v, at: .zero, linkSound: false)
        let next = try p.insert(media: cam.id, inTrack: v, at: first.end, linkSound: false)
        try p.trimStart(next.id, to: first.end + Time(seconds: 0.4))
        try p.move(next.id, toTrack: v, start: first.end)
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == v })
        p.tracks[t].clips[0].muted = true
        try p.setTransition(next.id, Transition())
        let before = fades(p, media: cam.id, outgoing: false)
        XCTAssertLessThan(try XCTUnwrap(before.first).start, first.end)
        _ = try p.nest(clipIDs: [first.id, next.id])
        XCTAssertEqual(fades(p, media: cam.id, outgoing: false), before)
    }
}
