import EditorCore
import XCTest
@testable import Editor

final class ClipboardMediaTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("From/Media") }
    private var target: URL { root.appendingPathComponent("To/Media") }

    override func setUpWithError() throws {
        for folder in [source, target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func selection() throws -> (Project, ClipClipboard, MediaItem) {
        var project = Project(name: "Source")
        var take = MediaItem(name: "Take", kind: .video, fileName: "take.mov", duration: Time(seconds: 2),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        take.audioStreams = [MediaAudioStream(index: 0, trackID: 5), MediaAudioStream(index: 1, trackID: 11)]
        project.media = [take]
        try Data([1]).write(to: source.appendingPathComponent(take.fileName))
        let video = project.videoTracks[0].id
        let a = try project.insert(media: take.id, inTrack: video, at: .zero, streams: .separate)
        let b = try project.insert(media: take.id, inTrack: video, at: take.duration, streams: .merged)
        _ = try project.group([a.id, b.id])
        let compound = try project.nest(clipIDs: project.selectionClosure([a.id]))
        // Groups stop at the sequence boundary. Group the two cuts inside it.
        let innerID = try XCTUnwrap(project.clip(compound)?.mediaID)
        var inner = try XCTUnwrap(project.focused(on: innerID))
        _ = try inner.group([a.id, b.id])
        project.absorb(inner)
        let outer = try project.nest(clipIDs: [compound])
        return (project, try ClipClipboard.decode(project.copy(clips: [outer]).encoded()), take)
    }

    func testDuplicateWithRelinkedMediaKeepsBothRecordingsAndNestedMicRouting() throws {
        let (sourceProject, board, take) = try selection()
        var destination = sourceProject
        destination.id = UUID()
        destination.media[0].fileName = "replacement.mov"
        destination.media[0].audioStreams = [MediaAudioStream(index: 0, trackID: 8),
                                             MediaAudioStream(index: 1, trackID: 14)]
        let old = target.appendingPathComponent("replacement.mov")
        try Data([2]).write(to: old)
        let before = destination.nested
        try ClipboardMedia.validate(board)
        let result = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
        let incoming = try XCTUnwrap(result.added.first)
        XCTAssertNotEqual(incoming.id, take.id)
        XCTAssertEqual(incoming.audioStreams, take.audioStreams)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(incoming.fileName)), Data([1]))
        let ids = try destination.paste(result.board, at: destination.duration)
        XCTAssertEqual(destination.problems(), [])
        XCTAssertEqual(destination.nested.count, 4)
        for seq in before { XCTAssertEqual(destination.nestedSequence(seq.id), seq) }
        let outerID = try XCTUnwrap(ids.compactMap { destination.clip($0) }.first?.mediaID)
        let outer = try XCTUnwrap(destination.focused(on: outerID))
        let innerID = try XCTUnwrap(outer.videoTracks.first?.clips.first?.mediaID)
        let inner = try XCTUnwrap(destination.focused(on: innerID))
        let sounds = inner.audioTracks.flatMap(\.clips)
        XCTAssertEqual(sounds.map(\.audioStreamIndex).sorted(), [0, 0, 1])
        XCTAssertEqual(sounds.filter { $0.audioStream == Clip.allAudioStreams }.count, 1)
        XCTAssertTrue(sounds.allSatisfy { $0.mediaID == incoming.id })
        let picture = try XCTUnwrap(inner.videoTracks.first?.clips.first)
        XCTAssertEqual(inner.selectionClosure([picture.id]).count, 5)
        XCTAssertEqual(try Data(contentsOf: old), Data([2]))
        let repeated = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
        XCTAssertTrue(repeated.added.isEmpty)
        let again = try destination.paste(repeated.board, at: destination.duration)
        XCTAssertEqual(again.compactMap { destination.clip($0) }.first?.mediaID, outerID)
        XCTAssertEqual(destination.nested.count, 4)
        XCTAssertEqual(destination.problems(), [])
    }

    func testDuplicateWithAnEditedInnerMixKeepsBothEditsAndReusesOnlyAnUnchangedPaste() throws {
        let (original, board, take) = try selection()
        var destination = original
        destination.id = UUID()
        try Data([1]).write(to: target.appendingPathComponent(take.fileName))
        let inner = try XCTUnwrap(destination.nested.firstIndex {
            $0.tracks.flatMap(\.clips).contains { $0.mediaID == take.id }
        })
        let track = try XCTUnwrap(destination.nested[inner].tracks.firstIndex { $0.kind == .audio && !$0.clips.isEmpty })
        destination.nested[inner].tracks[track].clips[0].volume = 0.25
        let before = destination.nested
        func paste() throws -> UUID {
            let result = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
            XCTAssertTrue(result.added.isEmpty)
            let ids = try destination.paste(result.board, at: destination.duration)
            let outerID = try XCTUnwrap(ids.compactMap { destination.clip($0) }.first?.mediaID)
            let outer = try XCTUnwrap(destination.focused(on: outerID))
            return try XCTUnwrap(outer.videoTracks.first?.clips.first?.mediaID)
        }
        let pasted = try paste()
        XCTAssertNotEqual(pasted, before[inner].id)
        XCTAssertEqual(destination.nestedSequence(pasted)?.tracks[track].clips[0].volume, 1)
        XCTAssertEqual(try paste(), pasted)
        XCTAssertEqual(destination.nested.count, 4)
        let edited = try XCTUnwrap(destination.nested.firstIndex { $0.id == pasted })
        destination.nested[edited].tracks[track].clips[0].volume = 0.5
        let newCopy = try paste()
        XCTAssertNotEqual(newCopy, pasted)
        XCTAssertEqual(destination.nestedSequence(newCopy)?.tracks[track].clips[0].volume, 1)
        XCTAssertEqual(destination.nestedSequence(pasted)?.tracks[track].clips[0].volume, 0.5)
        for sequence in before { XCTAssertEqual(destination.nestedSequence(sequence.id), sequence) }
        XCTAssertEqual(destination.problems(), [])
    }

    func testRepeatedPasteReusesFrameConvertedSequencesAndRenewedEffects() throws {
        var (original, _, take) = try selection()
        let inner = try XCTUnwrap(original.nested.first { $0.tracks.flatMap(\.clips).contains { $0.mediaID == take.id } })
        var focus = try XCTUnwrap(original.focused(on: inner.id))
        let picture = try XCTUnwrap(focus.videoTracks.first?.clips.first)
        _ = try focus.addEffect(.gaussianBlur, to: picture.id)
        original.absorb(focus)
        let outer = try XCTUnwrap(original.videoTracks.first?.clips.first)
        let board = try original.copy(clips: [outer.id])
        var destination = Project(name: "Destination")
        try destination.changeSettings(rate: .fps25)
        for _ in 0..<2 {
            let result = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
            _ = try destination.paste(result.board, at: destination.duration)
        }
        XCTAssertEqual(destination.nested.count, 2)
        XCTAssertEqual(destination.problems(), [])
    }

    func testExistingFileIsNeitherAdoptedNorRemovedWhenPasteFails() throws {
        let (_, board, take) = try selection()
        var destination = Project(name: "Other project")
        var other = take
        other.id = UUID()
        destination.media = [other]
        let url = target.appendingPathComponent(take.fileName)
        try Data([2]).write(to: url)
        let result = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
        let incoming = try XCTUnwrap(result.added.first)
        XCTAssertNotEqual(incoming.fileName, other.fileName)
        let copied = target.appendingPathComponent(incoming.fileName)
        XCTAssertEqual(try Data(contentsOf: copied), Data([1]))
        result.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.path))
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
        try FileManager.default.removeItem(at: source.appendingPathComponent(take.fileName))
        let offline = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
        XCTAssertEqual(offline.missing, 1)
        XCTAssertEqual(offline.board.mediaWithFiles.first?.fileName, "")
    }

    func testReplacementDuringPlaybackPreparationInvalidatesNewAndReusedFiles() throws {
        let (sourceProject, board, take) = try selection()
        for reuse in [false, true] {
            var destination = reuse ? sourceProject : Project(name: "Destination")
            destination.id = UUID()
            let url = target.appendingPathComponent(take.fileName)
            if reuse { try Data([1]).write(to: url, options: .atomic) }
            let pending = try ClipboardMedia.prepare(board, from: source, to: target, destination: destination)
            XCTAssertEqual(pending.added.isEmpty, reuse)
            XCTAssertTrue(pending.destinationUnchanged)
            try Data([9]).write(to: url, options: .atomic)
            XCTAssertFalse(pending.destinationUnchanged)
            pending.discard()
            XCTAssertEqual(try Data(contentsOf: url), Data([9]))
        }
    }

    func testRejectsInvalidReferencesAndSymlinks() throws {
        let (_, valid, take) = try selection()
        let i = try XCTUnwrap(valid.media.firstIndex { $0.id == take.id })
        var malformed = valid
        malformed.media[i].fileName = "name/\u{301}file.mov"
        XCTAssertThrowsError(try ClipboardMedia.validate(malformed))
        malformed = valid
        malformed.media.append(MediaItem(name: "Not selected", kind: .audio, fileName: "other.m4a", duration: .zero))
        XCTAssertThrowsError(try ClipboardMedia.validate(malformed))
        let url = source.appendingPathComponent(take.fileName)
        try FileManager.default.removeItem(at: url)
        let privateFile = root.appendingPathComponent("other.mov")
        try Data([1]).write(to: privateFile)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: privateFile)
        XCTAssertThrowsError(try ClipboardMedia.prepare(valid, from: source, to: target,
                                                        destination: Project(name: "Target")))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }
}
