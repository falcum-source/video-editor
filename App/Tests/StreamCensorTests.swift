import EditorCore
import XCTest
@testable import Editor

final class StreamCensorTests: XCTestCase {
    private func fixture() throws -> (Project, Clip, WordCensor) {
        var project = Project(name: "Game and mic")
        let duration = Time(seconds: 3)
        var item = MediaItem(name: "Recording", kind: .video, fileName: "game.mov", duration: duration,
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        project.media.append(item)
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero, streams: .separate)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.4))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: cleanup).first)
        let custom = WordCensor.encode([0, 0.5, 0, -0.5], reverse: false)
        try project.autoCensor(files, choices: [hit.id: .custom], cleanup: cleanup, pitch: 880, level: 0.35,
                               replacements: [hit.id: [1: custom]])
        return (project, picture, try XCTUnwrap(project.audioTracks[1].clips.first?.censors?.first))
    }

    private func verify(_ project: Project, _ expected: WordCensor, file: StaticString = #filePath, line: UInt = #line) {
        var applied: [WordCensor] = []
        let sounds = project.audioTracks.flatMap(\.clips)
        XCTAssertEqual(sounds.flatMap { $0.censors ?? [] }, [expected], file: file, line: line)
        for sound in sounds {
            for stream in project.audioStreams(of: sound) {
                var lane = AudioLaneProgram()
                lane.add(sound, stream: stream)
                let edits = lane.pieces.flatMap { $0.censors.map(\.edit) }
                if stream == 0 { XCTAssertTrue(edits.isEmpty, file: file, line: line) }
                applied += edits
            }
        }
        XCTAssertEqual(applied, [expected], file: file, line: line)
    }

    @MainActor
    func testRelinkCannotSilenceNestedMicOrLoseItsMergedCensor() async throws {
        let (original, picture, _) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: original, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        var mono = try XCTUnwrap(original.mediaItem(picture.mediaID))
        mono.fileName = "mono.mov"
        mono.audioStreams = nil
        XCTAssertEqual(mono.audioStreamCount, 1)
        XCTAssertTrue(model.mergeAudioStreams(clipID: picture.id))
        for var project in [original, model.project] {
            _ = try project.nest(clipIDs: [picture.id], name: "Interview")
            do {
                _ = try await EditorModel.relinkProposal(project, mediaID: picture.mediaID, file: mono, start: nil)
                XCTFail("Relink must preserve the selected or censored microphone track")
            } catch RelinkError.missingTrack(let index) {
                XCTAssertEqual(index, 1)
            }
            var stereo = mono
            stereo.audioStreams = original.mediaItem(picture.mediaID)?.audioStreams
            let (proposal, _) = try await EditorModel.relinkProposal(project, mediaID: picture.mediaID, file: stereo, start: nil)
            XCTAssertTrue(proposal.problems().isEmpty)
        }
    }

    @MainActor
    func testMicReplacementFollowsPlaybackAndUndo() throws {
        let (original, picture, edit) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: original, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        verify(model.project, edit)
        XCTAssertTrue(model.setAudioStream(1, clipID: picture.id))
        verify(model.project, edit)
        model.undo()
        XCTAssertEqual(model.project, original)
        XCTAssertTrue(model.mergeAudioStreams(clipID: picture.id))
        verify(model.project, edit)
        XCTAssertTrue(model.separateAudioStreams(clipID: picture.id))
        verify(model.project, edit)
        model.undo()
        verify(model.project, edit)
        model.undo()
        XCTAssertEqual(model.project, original)
    }

    @MainActor
    func testSingleStreamSwitchRetainsInactiveEditsUntilTheMicReturns() throws {
        let (original, picture, edit) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: original, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertTrue(model.mergeAudioStreams(clipID: picture.id))
        XCTAssertTrue(model.setAudioStream(0, clipID: picture.id))
        let sound = try XCTUnwrap(model.project.audioTracks[0].clips.first)
        var lane = AudioLaneProgram()
        lane.add(sound, stream: 0)
        XCTAssertTrue(lane.isEmpty)
        XCTAssertTrue(model.setAudioStream(1, clipID: picture.id))
        verify(model.project, edit)
    }
}
