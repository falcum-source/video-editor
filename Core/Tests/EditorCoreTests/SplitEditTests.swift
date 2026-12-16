import XCTest
@testable import EditorCore

/// J and L cuts (SplitEdit.swift).
final class SplitEditTests: XCTestCase {
    func testAnEdgeMovesAloneAndThePairIsUnlinked() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))
        let sound = p.linkedClips(of: picture.id)[1].id
        let end = picture.end
        try p.trimEdgeAlone(picture.id, atStart: false, to: end - s(1))
        XCTAssertEqual(p.clip(picture.id)?.end, end - s(1))
        XCTAssertEqual(p.clip(sound)?.end, end)
        XCTAssertNil(p.clip(picture.id)?.linkID)
        XCTAssertNil(p.clip(sound)?.linkID)
        XCTAssertEqual(p.problems(), [])

        var (q, video2, _, _, w1, _) = makeProject()
        let pic2 = try q.insert(media: video2, inTrack: w1, at: s(4))
        let snd2 = q.linkedClips(of: pic2.id)[1].id
        try q.trimEdgeAlone(pic2.id, atStart: true, to: s(5))
        XCTAssertEqual(q.clip(pic2.id)?.start, s(5))
        XCTAssertEqual(q.clip(snd2)?.start, s(4))
        XCTAssertEqual(q.problems(), [])
    }

    func testALockedTrackRefusesAndChangesNothing() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        p.tracks[0].locked = true
        let before = p
        XCTAssertThrowsError(try p.trimEdgeAlone(picture.id, atStart: true, to: s(1)))
        XCTAssertEqual(p, before)
    }
}
