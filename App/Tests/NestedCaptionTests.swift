import EditorCore
import XCTest
@testable import Editor

final class NestedCaptionTests: XCTestCase {
    private func fixture() throws -> (project: Project, host: UUID, file: Transcript) {
        var p = Project(name: "Interview")
        p.settings.frameRate = .fps30
        let input = MediaItem(name: "Voice", kind: .video, fileName: "voice.mov", duration: Time(seconds: 4),
                              width: 640, height: 360, frameRate: .fps30, hasAudio: true)
        p.media = [input]
        let clip = try p.insert(media: input.id, inTrack: p.videoTracks[0].id, at: Time(seconds: 3))
        let file = Transcript(mediaID: input.id, locale: "en", words: [
            TranscriptWord(text: "Corrected", start: Time(seconds: 0.4), duration: Time(seconds: 0.4), speaker: 0),
            TranscriptWord(text: "second", start: Time(seconds: 1.75), duration: Time(seconds: 0.5), speaker: 1),
            TranscriptWord(text: "last", start: Time(seconds: 3.625), duration: Time(seconds: 0.25), speaker: 0)
        ])
        let host = try p.nest(clipIDs: [clip.id])
        return (p, host, file)
    }

    private func request(_ p: Project, _ file: Transcript) -> CaptionGeneration {
        CaptionGeneration(project: p, path: [], style: CaptionStyle(), previous: [], files: [file.mediaID: file],
                          nestedRoutes: [file.mediaID: [0]])
    }

    func testOnlyOptInReusesCorrectedWordsAcrossNestedCutAndKeepsEditIDsPrivate() throws {
        for cuts in [[5.0], [4.95, 5.1]] {
            let sample = try fixture()
            var p = sample.project
            var id = try p.nest(clipIDs: [sample.host])
            for cut in cuts { id = try p.split(id, at: Time(seconds: cut)).right }
            let before = p
            let selected = request(p, sample.file)
            var standard = selected
            standard.nestedRoutes = nil
            XCTAssertThrowsError(try standard.prepare())
            let result = try selected.prepare()
            XCTAssertEqual(result.recordings, [sample.file.mediaID])
            XCTAssertEqual(result.project.duration, before.duration)
            XCTAssertEqual(result.project.nested, before.nested)
            XCTAssertEqual(result.project.tracks.filter { !$0.isCaptions }, before.tracks)
            let words = result.project.captionTracks.flatMap(\.clips).flatMap { $0.title?.words ?? [] }
            XCTAssertEqual(words.map(\.speaker), [0, 1, 0])
            XCTAssertEqual(words.map { $0.text.lowercased() }, ["corrected", "second", "last"])
            XCTAssertThrowsError(try request(result.project, sample.file).prepare())
            XCTAssertFalse(selected.isCurrent(in: result.project, path: [], transcripts: [sample.file.mediaID: sample.file]))
            XCTAssertFalse(selected.isCurrent(in: before, path: [UUID()], transcripts: [sample.file.mediaID: sample.file]))
        }
    }

    func testRepeatedHostAndDoubleSpeedUseRealSourceOffsets() throws {
        let sample = try fixture()
        var p = sample.project
        let host = try XCTUnwrap(p.clip(sample.host))
        try p.setSpeed(host.id, 2)
        try p.insert(media: host.mediaID, inTrack: p.videoTracks[0].id, at: Time(seconds: 8))
        let files = [sample.file.mediaID: sample.file]
        let view = try NestedCaptionInput.timeline(p, files: files, routes: [sample.file.mediaID: [0]])
        let words = CaptionTranscript.words(view, files: files)
        XCTAssertEqual(words.map(\.start), [3.2, 3.875, 4.8125, 8.4, 9.75, 11.625].map { Time(seconds: $0) })
        let result = try request(p, sample.file).prepare()
        XCTAssertEqual(result.project.duration, p.duration)
    }

    func testRefusesTrimmedWordsSilenceMissingRoutesAndProtectedEditsEvenAllowingPartial() throws {
        let sample = try fixture()
        let file = sample.file
        func reject(_ p: Project) { XCTAssertThrowsError(try request(p, file).prepare(allowPartial: true)) }
        var p = sample.project
        try p.trimStart(sample.host, to: Time(seconds: 5))
        reject(p)
        p = sample.project
        let host = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio && !$0.clips.isEmpty })
        p.tracks[host].volume = 0
        reject(p)
        p = sample.project
        p.tracks[host].muted = true
        reject(p)
        p = sample.project
        let mic = try XCTUnwrap(p.nested[0].tracks.firstIndex { $0.kind == .audio })
        p.nested[0].tracks[mic].clips[0].isEnabled = false
        reject(p)
        p = sample.project
        var missing = request(p, file)
        missing.nestedRoutes = [:]
        XCTAssertThrowsError(try missing.prepare())
        missing.nestedRoutes = [file.mediaID: [1]]
        XCTAssertThrowsError(try missing.prepare())
        let seq = p.nested[0].id
        var inner = try XCTUnwrap(p.focused(on: seq))
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["second"])
        let files = [file.mediaID: file]
        let hit = try XCTUnwrap(inner.censorHits(files, cleanup: cleanup).first)
        try inner.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 440, level: 0.2)
        p.absorb(inner)
        reject(p)
        p = sample.project
        let track = p.addTrack(.video)
        try p.insertTitle(TitleContent(text: "***"), inTrack: track, at: .zero)
        reject(p)
    }
}
