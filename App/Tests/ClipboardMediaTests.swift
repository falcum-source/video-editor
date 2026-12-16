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
