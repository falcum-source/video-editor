import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class CaptionAudioGuardTests: XCTestCase {
    @MainActor
    func testReplacementDuringPermissionRecognitionAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(folder: root)
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: Time(seconds: 2), hasAudio: true)
        let other = MediaItem(name: "Room", kind: .audio, fileName: "room.m4a", duration: item.duration, hasAudio: true)
        try SampleMedia.makeTone(at: library.url(item), seconds: 2, frequency: 440)
        try SampleMedia.makeTone(at: library.url(other), seconds: 2, frequency: 880)
        var p = Project(name: "Recording")
        p.media = [item, other]
        let mic = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        let room = Clip(mediaID: other.id, start: .zero, duration: other.duration)
        p.tracks = [Track(kind: .audio, name: "Mic", clips: [mic]),
                    Track(kind: .audio, name: "Room", clips: [room])]
        await library.open(p.media)
        let awaitingPermission = CaptionAudioGuard(p, library: library)
        let run = CaptionAudioGuard(p, library: library)
        let chosen = p.captionListening(.tracks([p.tracks[0].id]))
        let first = try run.capture(chosen)
        XCTAssertEqual(Set(first.inputs.keys), [mic.id])
        let before = try XCTUnwrap(library.entry(item.id))
        let changedBytes = try Data(contentsOf: library.url(other))
        // Same path, same track numbers. The last PCM read might already
        // contain the replacement even if the library hasn't been reloaded.
        try changedBytes.write(to: library.url(item), options: .atomic)
        XCTAssertEqual(library.entry(item.id)?.loadID, before.loadID)
        let publish = await run.isCurrent()
        XCTAssertFalse(publish)
        await library.open(p.media)
        XCTAssertEqual(before.streams.map(\.trackID), library.entry(item.id)?.streams.map(\.trackID))
        XCTAssertThrowsError(try awaitingPermission.capture(chosen))
        XCTAssertThrowsError(try run.capture(p)) // The automatic full-mix retry cannot change files.

        let retry = CaptionAudioGuard(p, library: library)
        _ = try retry.capture(chosen)
        try FileManager.default.removeItem(at: library.url(other))
        let micOnly = await retry.isCurrent()
        XCTAssertTrue(micOnly)
        _ = try retry.capture(p)
        let full = await retry.isCurrent()
        XCTAssertFalse(full)
    }

    @MainActor
    func testReverseSidecarReplacedDuringPlacementInvalidatesNestedAndRepeatedClip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(folder: root)
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: Time(seconds: 2), hasAudio: true)
        let reversed = MediaItem(name: "Reverse", kind: .audio, fileName: "reverse.m4a", duration: item.duration, hasAudio: true)
        try SampleMedia.makeTone(at: library.url(item), seconds: 2)
        try SampleMedia.makeTone(at: library.url(reversed), seconds: 2)
        await library.open([item, reversed])
        let entry = try XCTUnwrap(library.entry(reversed.id))
        let revision = try XCTUnwrap(entry.fileIdentity)
        var copy = ReversedMedia.Copy(video: nil, audio: entry.audio, assets: [entry.asset])
        copy.sourceRevision = library.entry(item.id)?.fileIdentity
        copy.audioFiles = [0: (library.url(reversed), revision)]
        var p = Project(name: "Cuts")
        p.media = [item]
        var first = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        first.reversed = true
        let next = Clip(mediaID: item.id, start: first.end, duration: item.duration)
        p.tracks = [Track(kind: .audio, name: "Mic", clips: [first, next])]
        _ = try p.nest(clipIDs: [first.id, next.id], name: "Scene")
        XCTAssertThrowsError(try CaptionAudioGuard(p, library: library).capture(p))
        library.reversed.set(copy, for: item.id)
        let run = CaptionAudioGuard(p, library: library)
        let inputs = try run.capture(p)
        XCTAssertEqual(inputs.inputs.count, 2)
        let current = await run.isCurrent()
        XCTAssertTrue(current)
        try Data(contentsOf: library.url(item)).write(to: library.url(reversed), options: .atomic)
        let stale = await run.isCurrent()
        XCTAssertFalse(stale)
    }
}
