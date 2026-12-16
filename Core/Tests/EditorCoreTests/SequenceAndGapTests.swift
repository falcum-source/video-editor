import XCTest
@testable import EditorCore

/// Close gaps, new sequences and copies of sequences: rules the Windows app had first (Windows/core/src/groups.rs
/// and nesting.rs), the same tests on both sides.
final class SequenceAndGapTests: XCTestCase {
    func testCloseGapsPullsClipsTogetherWithTheirSound() throws {
        var p = Project(name: "t")
        let video = MediaItem(name: "v", kind: .video, fileName: "v.mp4", duration: s(2), hasAudio: true)
        p.media.append(video)
        let v1 = p.tracks[0].id
        // Clips at 1 s, 4 s and 8 s, each with its sound linked on A1.
        for at in [1.0, 4.0, 8.0] { _ = try p.insert(media: video.id, inTrack: v1, at: s(at), mode: .overwrite) }
        XCTAssertEqual(try p.closeGaps(on: v1), 3)
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [s(0), s(2), s(4)])
        XCTAssertEqual(p.tracks[1].clips.map(\.start), [s(0), s(2), s(4)])
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try p.closeGaps(on: v1), 0, "nothing left to close")
        // A clip on A1 alone, in the way of a linked sound moving back: that gap stays.
        var q = Project(name: "q")
        let music = MediaItem(name: "m", kind: .audio, fileName: "m.wav", duration: s(1), hasAudio: true)
        q.media = [video, music]
        let qv1 = q.tracks[0].id, qa1 = q.tracks[1].id
        _ = try q.insert(media: video.id, inTrack: qv1, at: s(3), mode: .overwrite)
        _ = try q.insert(media: music.id, inTrack: qa1, at: s(1), mode: .overwrite, linkSound: false)
        XCTAssertEqual(try q.closeGaps(on: qv1), 0)
        XCTAssertEqual(q.tracks[0].clips[0].start, s(3))
        q.tracks[0].locked = true
        XCTAssertThrowsError(try q.closeGaps(on: qv1)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
    }

    func testNewAndDuplicatedSequencesAreWholeAndApart() throws {
        var p = Project(name: "t")
        let a = try p.newSequence()
        XCTAssertEqual(p.nestedSequence(a)?.name, "Sequence 1")
        XCTAssertEqual(p.mediaItem(a)?.kind, .sequence)
        XCTAssertEqual(p.nestedSequence(a)?.tracks.count, 2)
        // Edit inside it, then copy it.
        var view = try XCTUnwrap(p.focused(on: a))
        let item = MediaItem(name: "clip", kind: .video, fileName: "c.mp4", duration: s(4))
        view.media.append(item)
        _ = try view.insert(media: item.id, inTrack: view.tracks[0].id, at: .zero, mode: .overwrite, linkSound: false)
        p.absorb(view)
        XCTAssertEqual(p.mediaItem(a)?.duration, s(4))
        let b = try p.duplicateSequence(a)
        let sa = try XCTUnwrap(p.nestedSequence(a)), sb = try XCTUnwrap(p.nestedSequence(b))
        XCTAssertEqual(sb.name, "Sequence 1 copy")
        XCTAssertEqual(sb.duration, sa.duration)
        XCTAssertNotEqual(sb.tracks[0].clips[0].id, sa.tracks[0].clips[0].id)
        XCTAssertNotEqual(sb.tracks[0].id, sa.tracks[0].id)
        XCTAssertEqual(p.problems(), [])
        XCTAssertThrowsError(try p.duplicateSequence(UUID()))
        // Not from inside a sequence's view.
        var inside = try XCTUnwrap(p.focused(on: a))
        XCTAssertThrowsError(try inside.newSequence(name: "x"))
        XCTAssertEqual(try p.newSequence(name: "  Intro "), p.nested.last?.id)
        XCTAssertEqual(p.nested.last?.name, "Intro")
    }
}
