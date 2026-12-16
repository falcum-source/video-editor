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
        XCTAssertThrowsError(try ledger.prepare(audio, revision: a, in: folder, expected: stale).publish())
        try ledger.prepare(audio, revision: b, in: folder, expected: ledger.read()).publish()
        XCTAssertNoThrow(try ledger.require([audio]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in b.renderToken })
        XCTAssertThrowsError(try ledger.prepare(face, revision: b, in: folder, expected: stale).publish())
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
    }

    func testStagingNeverCommitsOverASecondApprovalOrAReplacedOriginal() throws {
        let a = try XCTUnwrap(audio.current(in: folder))
        let initial = ledger.read()
        let staged = try ledger.prepare(audio, revision: a, in: folder, expected: initial)
        let other = try ledger.prepare(face, revision: a, in: folder, expected: initial)
        try staged.publish()
        XCTAssertThrowsError(try other.publish())
        XCTAssertNoThrow(try ledger.require([audio]) { _ in a.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in a.renderToken })
        let prepared = try ledger.prepare(face, revision: a, in: folder, expected: ledger.read())
        try Data("other".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try prepared.publish())
        XCTAssertThrowsError(try ledger.require([face]) { _ in a.renderToken })
        let replacement = try XCTUnwrap(face.current(in: folder))
        XCTAssertThrowsError(try ledger.require([audio]) { _ in replacement.renderToken })
    }

    func testDamagedOrMissingReviewNeverApprovesAnUnseenRecording() throws {
        let a = try XCTUnwrap(audio.current(in: folder))
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
        try ledger.rememberNew([audio: a, face: a], in: folder)
        try Data("{}".utf8).write(to: ledger.file, options: .atomic)
        try ledger.rememberNew([audio: a, face: a], in: folder)
        XCTAssertThrowsError(try ledger.require([audio]) { _ in a.renderToken })
        try ledger.prepare(audio, revision: a, in: folder, expected: ledger.read()).publish()
        XCTAssertNoThrow(try ledger.require([audio]) { _ in a.renderToken })
        XCTAssertThrowsError(try ledger.require([face]) { _ in a.renderToken })
        var alias = file
        alias.fileName = "second.mov"
        XCTAssertThrowsError(try ledger.require([.init(alias, .audio)]) { _ in a.renderToken })
        let other = RecordingReviews(root: folder, project: UUID())
        try FileManager.default.copyItem(at: ledger.file, to: other.file)
        XCTAssertThrowsError(try other.require([audio]) { _ in a.renderToken })
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try ledger.prepare(face, revision: a, in: folder, expected: ledger.read()).publish())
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

    func testRepeatedMasksOnlyRequireOneCheckAndRespectExclusiveOutPoint() throws {
        var p = Project(name: "Interview")
        p.media = [file]
        let clip = try p.insert(media: file.id, inTrack: p.videoTracks[0].id, at: .zero)
        let position = try XCTUnwrap(p.locate(clip.id))
        let cut = Time(seconds: 0.5)
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        mask.opacity.keyframes = [Keyframe(time: .zero, value: 0, easing: .hold),
                                  Keyframe(time: cut, value: 1, easing: .hold)]
        var second = Mask(shape: .ellipse)
        second.mode = .blur
        second.centerY.keyframes = [Keyframe(time: .zero, value: 0.2)]
        second.opacity = mask.opacity
        p.tracks[position.track].clips[position.clip].masks = [mask, second]
        let intro = TimeRange(start: .zero, end: cut)
        let masked = TimeRange(start: cut, end: clip.end)
        XCTAssertTrue(RecordingReviews.required(p, range: intro, video: true, audio: true).isEmpty)
        XCTAssertEqual(RecordingReviews.required(p, range: masked, video: true, audio: true), [face])
        XCTAssertTrue(RecordingReviews.required(p, range: masked, video: false, audio: true).isEmpty)
        mask.opacity.keyframes = [
            Keyframe(time: .zero, value: 0, temporal: .init(outgoing: .bezier, outHandle: .init(speed: 5))),
            Keyframe(time: cut - Time(flicks: 1), value: 0, temporal: .init())
        ]
        p.tracks[position.track].clips[position.clip].masks = [mask]
        XCTAssertTrue(mask.needsRedaction(at: Time(seconds: 0.25)))
        XCTAssertEqual(RecordingReviews.required(p, range: intro, video: true, audio: false), [face])
        let first = try XCTUnwrap(face.current(in: folder))
        try ledger.prepare(face, revision: first, in: folder, expected: ledger.read()).publish()
        p.name = "Renamed timeline"
        p.media[0].name = "Renamed shot"
        let required = RecordingReviews.required(p, range: clip.range, video: true, audio: false)
        XCTAssertEqual(required, [face])
        XCTAssertNoThrow(try ledger.require(required) { $0.current(in: folder)?.renderToken })
    }

    func testProjectRenameCopyAndDeletionKeepIndependentReviewsAcrossLaunches() throws {
        let root = folder.appendingPathComponent("Projects")
        let initial = ProjectStore(root: root)
        var project = try initial.create(name: "Interview")
        project.media = [file]
        try project.append(media: file.id, toTrack: project.videoTracks[0].id)
        let media = initial.mediaFolder(project.id)
        let movie = media.appendingPathComponent(file.fileName)
        try FileManager.default.copyItem(at: url, to: movie)
        // Make the in-place write deterministic even on coarse timestamp filesystems.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: movie.path)
        try initial.save(project)
        let record = initial.recordingReviews(project.id)
        let seen = try XCTUnwrap(audio.current(in: media))
        try record.prepare(audio, revision: seen, in: media, expected: record.read()).publish()

        let reopened = ProjectStore(root: root)
        try reopened.rename(project.id, to: "New name")
        XCTAssertNoThrow(try reopened.recordingReviews(project.id).require([audio]) { $0.current(in: media)?.renderToken })
        let copy = try reopened.duplicate(project.id)
        let duplicate = ProjectStore(root: root)
        let independent = duplicate.recordingReviews(copy.id)
        let copiedFolder = duplicate.mediaFolder(copy.id)
        XCTAssertNoThrow(try independent.require([audio]) { $0.current(in: copiedFolder)?.renderToken })

        let handle = try FileHandle(forWritingTo: movie)
        try handle.write(contentsOf: Data("other".utf8))
        try handle.close()
        XCTAssertThrowsError(try record.require([audio]) { $0.current(in: media)?.renderToken })
        try FileManager.default.removeItem(at: movie)
        let offline = ProjectStore(root: root)
        let stale = offline.recordingReviews(project.id)
        XCTAssertThrowsError(try stale.require([audio]) { $0.current(in: media)?.renderToken })
        try Data("first".utf8).write(to: movie)
        XCTAssertThrowsError(try stale.require([audio]) { $0.current(in: media)?.renderToken })
        XCTAssertTrue(offline.delete(project.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.file.path))
        XCTAssertNoThrow(try independent.require([audio]) { $0.current(in: copiedFolder)?.renderToken })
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
