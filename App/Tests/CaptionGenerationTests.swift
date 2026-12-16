import EditorCore
import XCTest
@testable import Editor

final class CaptionGenerationTests: XCTestCase {
    private func request() throws -> CaptionGeneration {
        var project = Project(name: "Speaker review")
        let item = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a",
                             duration: Time(seconds: 8), hasAudio: true)
        project.media = [item]
        for start in [Time.zero, item.duration] {
            _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: start)
        }
        let file = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "First", start: .zero, duration: Time(seconds: 1), speaker: 0),
            TranscriptWord(text: "Second", start: Time(seconds: 3), duration: Time(seconds: 1), speaker: 1)
        ])
        let id = try project.addCaptions([(text: "Original", range: TimeRange(start: .zero, duration: item.duration))])
        let previous = try XCTUnwrap(project.track(id))
        return CaptionGeneration(project: project, path: [], style: CaptionStyle().withSpeakerColors(count: 2),
                                 previous: [previous], files: [item.id: file])
    }

    func testPlacementIsPrivateUntilPublishedAndKeepsRepeatedSpeakers() throws {
        let plan = try request()
        let made = try plan.prepare()
        let files = try XCTUnwrap(plan.files)
        XCTAssertEqual(made.recordings, Set(files.keys))
        XCTAssertEqual(CaptionTranscript.spokenRecordings(plan.project, files: files), made.recordings)
        XCTAssertTrue(CaptionTranscript.spokenRecordings(plan.project, files: [:]).isEmpty)
        let old = try XCTUnwrap(plan.previous.first)
        XCTAssertFalse(old.hidden)
        XCTAssertEqual(plan.project.track(old.id), old)
        XCTAssertEqual(made.project.track(old.id)?.hidden, true)
        let track = try XCTUnwrap(made.project.captionTracks.first { !$0.hidden })
        XCTAssertEqual(track.clips.compactMap { $0.title?.words.first?.speaker }, [0, 1, 0, 1])
        let again = CaptionGeneration(project: made.project, path: [], style: plan.style,
                                      previous: [], files: plan.files)
        XCTAssertThrowsError(try again.prepare()) { error in
            XCTAssertTrue(error.localizedDescription.contains("already exist"))
        }
    }

    func testStaleTranscriptPathAndUnrelatedProjectEditBlockPublication() throws {
        let request = try request()
        var files = try XCTUnwrap(request.files)
        var project = request.project
        XCTAssertTrue(request.isCurrent(in: project, path: [], transcripts: files))
        XCTAssertFalse(request.isCurrent(in: project, path: [UUID()], transcripts: files))
        project.name = "Changed while waiting"
        XCTAssertFalse(request.isCurrent(in: project, path: [], transcripts: files))
        let id = try XCTUnwrap(files.keys.first)
        files[id]?.words[0].speaker = 1
        XCTAssertFalse(request.isCurrent(in: request.project, path: [], transcripts: files))
    }

    func testCancelledPlacementCannotHideTheOriginalTrack() async throws {
        let request = try request()
        let worker = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try request.prepare()
        }
        do {
            _ = try await worker.value
            XCTFail("Cancelled captions must not be published")
        } catch is CancellationError {}
        XCTAssertEqual(request.project.captionTracks, request.previous)
    }
}
