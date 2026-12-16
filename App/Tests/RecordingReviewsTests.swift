import EditorCore
import Foundation
import XCTest
@testable import Editor

final class RecordingReviewsTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let file = MediaItem(name: "Interview", kind: .video, fileName: "Café.mov", duration: Time(seconds: 1),
                                 width: 160, height: 90, frameRate: .fps30, hasAudio: true)
    private var url: URL { folder.appendingPathComponent(file.fileName) }
    private var audio: RecordingReviews.Source { .init(file, .audio) }
    private var face: RecordingReviews.Source { .init(file, .picture) }
    private var ledger: RecordingReviews { RecordingReviews(root: folder, project: file.id) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: url)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testColdLaunchSameNameAndLengthCannotResetApproval() throws {
        let a = try XCTUnwrap(audio.current(in: folder))
        try ledger.rememberNew([audio: a, face: a], in: folder)
        XCTAssertNoThrow(try ledger.require([audio, face]) { _ in a.renderToken })
        let stale = ledger.read()
        try Data("other".utf8).write(to: url, options: .atomic)
        let b = try XCTUnwrap(audio.current(in: folder))
        XCTAssertNotEqual(a, b)
        try ledger.rememberNew([audio: b, face: b], in: folder)
        XCTAssertThrowsError(try ledger.require([audio]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.confirm(audio, revision: a, in: folder, expected: stale))
        try ledger.confirm(audio, revision: b, in: folder, expected: ledger.read())
        XCTAssertNoThrow(try ledger.require([audio]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.confirm(face, revision: b, in: folder, expected: stale))
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
    }

    func testDamagedOrMissingReviewNeverApprovesAnUnseenRecording() throws {
        let a = try XCTUnwrap(audio.current(in: folder))
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
        try ledger.rememberNew([audio: a, face: a], in: folder)
        try Data("{}".utf8).write(to: ledger.file, options: .atomic)
        try ledger.rememberNew([audio: a, face: a], in: folder)
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
        try ledger.confirm(audio, revision: a, in: folder, expected: ledger.read())
        XCTAssertNoThrow(try ledger.require([audio]) { _ in a.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in a.renderToken })
        var alias = file
        alias.fileName = "second.mov"
        XCTAssertThrowsError(try ledger.require([.init(alias, .audio)]) { _ in a.renderToken })
        let other = RecordingReviews(root: folder, project: UUID())
        try FileManager.default.copyItem(at: ledger.file, to: other.file)
        XCTAssertThrowsError(try other.require([audio]) { _ in a.renderToken })
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try ledger.confirm(face, revision: a, in: folder, expected: ledger.read()))
        XCTAssertThrowsError(try ledger.require([audio]) { _ in nil })
    }

    func testOnlyProtectedExportsNeedReviewIncludingNestedTimeline() throws {
        var p = Project(name: "Cut")
        p.media = [file]
        let inserted = try p.insert(media: file.id, inTrack: p.videoTracks[0].id, at: .zero)
        let whole = inserted.range
        let later = TimeRange(start: Time(seconds: 0.8), end: whole.end)
        func need(_ window: TimeRange, video: Bool = true, sound: Bool = true) -> Set<RecordingReviews.Source> {
            RecordingReviews.required(p, range: window, video: video, audio: sound)
        }
        XCTAssertTrue(need(whole).isEmpty)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 0.2), duration: Time(seconds: 0.2))
        let words = [file.id: Transcript(mediaID: file.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(p.censorHits(words, cleanup: cleanup).first)
        try p.autoCensor(words, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.3)
        XCTAssertEqual(need(whole), [audio])
        XCTAssertTrue(need(later).isEmpty)
        XCTAssertTrue(need(whole, sound: false).isEmpty)
        let audible = p
        for lane in p.tracks.indices {
            for index in p.tracks[lane].clips.indices { p.tracks[lane].clips[index].muted = true }
        }
        XCTAssertTrue(need(whole).isEmpty)
        let sibling = Track(kind: .audio, name: "Game", clips: [Clip(mediaID: file.id, start: .zero, duration: whole.duration)])
        p.tracks.append(sibling)
        XCTAssertEqual(need(whole), [audio])
        p = audible
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        let at = try XCTUnwrap(p.locate(inserted.id))
        p.tracks[at.track].clips[at.clip].masks = [mask]
        XCTAssertEqual(need(whole), [audio, face])
        XCTAssertEqual(need(whole, video: false), [audio])
        XCTAssertEqual(need(whole, sound: false), [face])
        _ = try p.nest(clipIDs: [inserted.id], name: "Interview")
        XCTAssertEqual(need(whole), [audio, face])
        let queued = try ExportQueueFiles(project: p, settings: .init(), folder: folder)
        XCTAssertThrowsError(try queued.checkReviews(ledger, project: p, settings: .init()))
        let a = try XCTUnwrap(audio.current(in: folder))
        try ledger.rememberNew([audio: a, face: a], in: folder)
        XCTAssertNoThrow(try queued.checkReviews(ledger, project: p, settings: .init()))
        try Data("other".utf8).write(to: url, options: .atomic)
        XCTAssertNotNil(queued.problem(in: folder))
        let fresh = try ExportQueueFiles(project: p, settings: .init(), folder: folder)
        XCTAssertThrowsError(try fresh.checkReviews(ledger, project: p, settings: .init()))
    }

    func testDuplicateInheritsOnlyVerifiedOriginals() throws {
        let target = RecordingReviews(root: folder, project: UUID())
        let copy = folder.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        let original = try XCTUnwrap(audio.current(in: folder))
        try ledger.rememberNew([audio: original], in: folder)
        try FileManager.default.copyItem(at: url, to: copy.appendingPathComponent(file.fileName))
        try ledger.transfer([file], from: folder, to: target, in: copy)
        let copied = try XCTUnwrap(audio.current(in: copy))
        XCTAssertNotEqual(copied, original)
        XCTAssertNoThrow(try target.require([audio]) { _ in copied.renderToken })
        XCTAssertThrowsError(try target.require([face]) { _ in copied.renderToken })
        try Data("other".utf8).write(to: url, options: .atomic)
        let stale = RecordingReviews(root: folder, project: UUID())
        try ledger.transfer([file], from: folder, to: stale, in: copy)
        XCTAssertThrowsError(try stale.require([audio]) { _ in copied.renderToken })
    }
}
