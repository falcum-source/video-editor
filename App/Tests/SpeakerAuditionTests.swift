import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class SpeakerAuditionTests: XCTestCase {
    @MainActor
    func testAudioOnlyCompositionRoundsBothEdgesInsideTheSelectedWord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tone = root.appendingPathComponent("Source.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: tone)
        let entry = try XCTUnwrap(library.entry(item.id))
        let source = try XCTUnwrap(entry.audio(stream: 0))
        var project = Project(name: "Review")
        project.media = [item]
        let word = TranscriptWord(text: "Only", start: Time(seconds: 0.217891), duration: Time(seconds: 0.487655))
        let file = Transcript(mediaID: item.id, locale: "en", words: [word])
        let plan = try SpeakerPassage(root: project, project: project, transcript: file, source: item.id,
                                      timeline: [], selection: 0...0, saved: [0], trackIDs: [Int(source.trackID)])
        let composition = try await SpeakerAudition.audio(plan, from: entry)
        let tracks = try await composition.load(.tracks)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first as? AVCompositionTrack)
        XCTAssertEqual(track.mediaType, .audio)
        let clips = track.segments.filter { !$0.isEmpty }
        XCTAssertEqual(clips.count, 1)
        let segment = try XCTUnwrap(clips.first)
        XCTAssertEqual(segment.sourceTrackID, source.trackID)
        XCTAssertGreaterThanOrEqual(segment.timeMapping.source.start, word.start.cm)
        XCTAssertLessThanOrEqual(segment.timeMapping.source.end, word.end.cm)
        XCTAssertEqual(segment.timeMapping.source.duration.seconds, word.duration.seconds, accuracy: 0.0001)

        // The imported file was replaced in Files while the track object was cached.
        // Even byte-identical audio has the same track IDs but a new file identity.
        let local = library.url(item)
        try Data(contentsOf: tone).write(to: local, options: .atomic)
        do {
            _ = try await SpeakerAudition.audio(plan, from: entry)
            XCTFail("Audition accepted a replacement through the cached asset")
        } catch SpeakerPassage.Failure.changed {}
        let fresh = await library.prepare(item)
        _ = try await SpeakerAudition.audio(plan, from: fresh)
        try FileManager.default.removeItem(at: local)
        do {
            _ = try await SpeakerAudition.audio(plan, from: fresh)
            XCTFail("Audition accepted a deleted file")
        } catch SpeakerPassage.Failure.changed {}
    }

    @MainActor
    func testReviewDoesNotReplacePlayerAndCannotResumeAfterCancelOrUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Review")
        let tone = root.appendingPathComponent("Source.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: tone)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        let file = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "Quiet", start: Time(seconds: 0.4), duration: Time(seconds: 0.75))
        ])
        try model.transcripts.save(file, streams: [0])
        let timeline = try XCTUnwrap(model.player.player.currentItem)
        let audition = model.speakerAudition
        func start() {
            audition.start(model: model, source: item.id, timeline: [], selection: 0...0)
            XCTAssertEqual(audition.state, .preparing)
        }
        start()
        audition.stop()
        XCTAssertEqual(audition.state, .idle)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.player.player.currentItem === timeline)
        XCTAssertEqual(model.player.time, .zero)
        XCTAssertTrue(model.edit("Rename") { $0.name = "Review 2" })
        start()
        model.undo()
        XCTAssertEqual(audition.state, .idle)
        XCTAssertTrue(model.canRedo)
        start()
        model.player.play()
        XCTAssertEqual(audition.state, .idle)
        model.player.pause()
        start()
        var changed = file
        changed.words[0].text = "Corrected"
        try model.transcripts.save(changed, streams: [0])
        XCTAssertEqual(audition.state, .idle)
        start()
        model.close()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(audition.state, .idle)
        XCTAssertFalse(model.player.isPlaying)
        XCTAssertTrue(model.canRedo)
    }

    @MainActor
    func testPinChecksCensoredPassagesAndRelinkStopsAudition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Review")
        let tone = root.appendingPathComponent("Source.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 3)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: tone)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let file = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "secret", start: .zero, duration: Time(seconds: 0.35), speaker: 0),
            TranscriptWord(text: "clear", start: Time(seconds: 0.75), duration: Time(seconds: 1.75), speaker: 0)
        ])
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let files = [item.id: file]
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: cleanup).first)
        try project.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.4)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        try model.transcripts.save(file, streams: [0])
        let audition = model.speakerAudition
        func pin(_ i: Int) throws {
            try audition.checkExample(model: model, source: item.id, timeline: [], selection: i...i)
        }
        XCTAssertThrowsError(try pin(0)) { error in
            guard case SpeakerPassage.Failure.censored = error else { return XCTFail(error.localizedDescription) }
        }
        XCTAssertNoThrow(try pin(1))
        XCTAssertEqual(audition.state, .idle)
        audition.start(model: model, source: item.id, timeline: [], selection: 1...1)
        XCTAssertEqual(audition.state, .preparing)
        let result = await model.relink(mediaID: item.id, to: tone) { _ in true }
        XCTAssertNotNil(result)
        XCTAssertEqual(audition.state, .idle)
        XCTAssertThrowsError(try pin(1))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(audition.state, .idle)
    }
}
