import XCTest
@testable import EditorCore

/// Sync lock: a ripple edit on one track moves the later clips of sync-locked tracks too (as Premiere's), and
/// refuses when a clip on one of them is in the way. The same rules as Windows/core/tests/sync_lock.rs.
final class SyncLockTests: XCTestCase {
    private func s(_ x: Double) -> Time { Time(seconds: x) }

    /// V1: picture clips at 0 s and 2 s (2 s each, no sound). A1: music clips at 1 s (0.5 s long) and 5 s.
    private func sample(syncLocked: Bool = true, locked: Bool = false) throws -> (Project, UUID, UUID) {
        var p = Project(name: "Sync")
        let video = MediaItem(name: "v", kind: .video, fileName: "v.mp4", duration: s(2))
        let music = MediaItem(name: "m", kind: .audio, fileName: "m.wav", duration: s(0.5), hasAudio: true)
        p.media = [video, music]
        let v1 = p.tracks[0].id, a1 = p.tracks[1].id
        for at in [0.0, 2.0] { try p.insert(media: video.id, inTrack: v1, at: s(at), mode: .overwrite, linkSound: false) }
        for at in [1.0, 5.0] { try p.insert(media: music.id, inTrack: a1, at: s(at), mode: .overwrite, linkSound: false) }
        p.tracks[1].syncLocked = syncLocked
        p.tracks[1].locked = locked
        return (p, v1, a1)
    }

    private func starts(_ p: Project, _ t: Int) -> [Time] { p.tracks[t].clips.map(\.start) }

    func testWithoutSyncLockOtherTracksStayWhereTheyAre() throws {
        var (p, _, _) = try sample(syncLocked: false)
        try p.remove(p.tracks[0].clips[0].id, ripple: true)
        XCTAssertEqual(starts(p, 0), [s(0)])
        XCTAssertEqual(starts(p, 1), [s(1), s(5)])
    }

    func testARippleDeleteMovesASyncLockedTrackOrRefusesWhenItsClipIsInTheWay() throws {
        var (p, _, _) = try sample()
        // Taking out 2–4 s: the music at 5 s comes back to 3 s; the one at 1 s is before it.
        try p.remove(p.tracks[0].clips[1].id, ripple: true)
        XCTAssertEqual(starts(p, 1), [s(1), s(3)])
        XCTAssertEqual(p.problems(), [])
        // Taking out 0–2 s would push the music back into the one at 1 s, inside the cut: refused, nothing changes.
        var (q, _, _) = try sample()
        let before = q
        XCTAssertThrowsError(try q.remove(q.tracks[0].clips[0].id, ripple: true)) {
            XCTAssertEqual($0 as? EditError, .syncLockedClipInTheWay)
        }
        XCTAssertEqual(q, before)
    }

    func testARippleInsertMakesRoomOnSyncLockedTracks() throws {
        var (p, v1, _) = try sample()
        // 2 s put in at 1.2 s: on A1 the music at 1–1.5 s spans the point and stays, the one at 5 s moves to 7 s.
        try p.insert(media: p.media[0].id, inTrack: v1, at: s(1.2), mode: .ripple, linkSound: false)
        XCTAssertEqual(starts(p, 1), [s(1), s(7)])
        XCTAssertEqual(p.problems(), [])
    }

    func testALockedTrackStaysPutEvenWhenSyncLocked() throws {
        var (p, _, _) = try sample(locked: true)
        try p.remove(p.tracks[0].clips[1].id, ripple: true)
        XCTAssertEqual(starts(p, 1), [s(1), s(5)])
    }

    func testRippleTrimMovesSyncLockedTracks() throws {
        var (p, _, _) = try sample()
        _ = try p.rippleTrimEnd(p.tracks[0].clips[1].id, to: s(3))
        XCTAssertEqual(starts(p, 1), [s(1), s(4)])
    }

    func testTheFlagIsWrittenOnlyWhenOnAndReadBack() throws {
        var (p, _, _) = try sample(syncLocked: false)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p.tracks[1])) as? [String: Any]
        XCTAssertNil(plain?["syncLocked"], "a project that never uses it saves as before")
        p.tracks[1].syncLocked = true
        let back = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(p.tracks[1]))
        XCTAssertTrue(back.syncLocked)
        let old = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(p.tracks[0]))
        XCTAssertFalse(old.syncLocked)
    }
}
