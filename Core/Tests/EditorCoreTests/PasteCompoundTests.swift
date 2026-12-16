import XCTest
@testable import EditorCore

/// Pasting a compound clip whose nested sequence is gone or has changed since it was copied (Clipboard.swift).
final class PasteCompoundTests: XCTestCase {
    /// V1: the video 0–10 with its sound on A1, nested: the project, the compound clip and its sequence's id.
    func nested() throws -> (Project, before: Project, compound: UUID, sequence: UUID, inner: [UUID]) {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = try XCTUnwrap(p.linkedSound(of: picture))
        let before = p
        let compound = try p.nest(clipIDs: [picture.id])
        let sequence = try XCTUnwrap(p.clip(compound)?.mediaID)
        return (p, before, compound, sequence, [picture.id, sound.id])
    }

    func testASequenceBroughtBackAfterItsNestWasUndoneGetsNewClipIDs() throws {
        let (p, before, compound, sequence, inner) = try nested()
        let board = try p.copy(clips: [compound])
        // The nest undone: its clips are on the timeline again, under the ids the copied sequence holds.
        var q = before
        XCTAssertNil(q.nestedSequence(sequence))
        _ = try q.paste(board, at: s(20), mode: .overwrite)
        XCTAssertEqual(q.problems(), [])
        let seq = try XCTUnwrap(q.nestedSequence(sequence))
        let ids = seq.tracks.flatMap(\.clips).map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(Set(ids).isDisjoint(with: inner))
        XCTAssertTrue(inner.allSatisfy { q.clip($0) != nil })
        // Its picture and sound are still linked to each other, under a link of their own.
        let links = Set(seq.tracks.flatMap(\.clips).compactMap(\.linkID))
        XCTAssertEqual(links.count, 1)
        XCTAssertNotEqual(links.first, q.clip(inner[0])?.linkID)
    }

    func testTheSameWithTheSequenceOpen() throws {
        let (p, before, compound, _, _) = try nested()
        let board = try p.copy(clips: [compound])
        // Another sequence open: the main timeline isn't in the view, yet its clips keep their ids.
        var q = before
        let other = try q.newSequence(name: "Other")
        var view = try XCTUnwrap(q.focused(on: other))
        _ = try view.paste(board, at: .zero, mode: .overwrite)
        q.absorb(view)
        XCTAssertEqual(q.problems(), [])
    }

    func testACompoundClipCopiedBeforeItsSequenceGotShorterLengthensIt() throws {
        var (p, _, compound, sequence, inner) = try nested()
        let board = try p.copy(clips: [compound])
        try p.remove(clips: [compound])
        // Shortened inside to 4 seconds, with no compound clip left to keep its media at 10.
        var view = try XCTUnwrap(p.focused(on: sequence))
        let picture = try XCTUnwrap(view.tracks.flatMap(\.clips).first { $0.id == inner[0] })
        _ = try view.trimEnd(picture.id, to: s(4))
        p.absorb(view)
        XCTAssertEqual(p.mediaItem(sequence)?.duration, s(4))
        _ = try p.paste(board, at: s(20), mode: .overwrite)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.mediaItem(sequence)?.duration, s(10))
        // It shows nothing past the sequence's end, as one left over from a sequence shortened inside does.
        XCTAssertEqual(p.nestedSequence(sequence)?.duration, s(4))
    }
}
