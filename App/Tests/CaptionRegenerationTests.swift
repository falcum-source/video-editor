import EditorCore
import XCTest
@testable import Editor

final class CaptionRegenerationTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    func testRetimedMiddleTakeWithSameOpeningAndFinalFrameCanRegenerate() throws {
        var project = Project(name: "Interview")
        project.settings.frameRate = .fps30
        let media = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: t(56), hasAudio: true)
        project.media = [media]
        let middle = Clip(mediaID: media.id, start: t(8), duration: t(8), sourceStart: t(20))
        let audio = Track(kind: .audio, name: "Mic", clips: [
            Clip(mediaID: media.id, start: .zero, duration: t(8)),
            middle,
            Clip(mediaID: media.id, start: t(48), duration: t(8), sourceStart: t(48))
        ])
        project.tracks.append(audio)
        let file = Transcript(mediaID: media.id, locale: "en", words: [
            TranscriptWord(text: "First", start: t(1), duration: t(0.3)),
            TranscriptWord(text: "Middle", start: t(26), duration: t(0.4)),
            TranscriptWord(text: "Last", start: t(55.994), duration: t(0.006))
        ])
        func lines() -> [TimedCaption] {
            let words = CaptionTranscript.words(project, files: [media.id: file])
            let lines = Project.timedCaptionLines(Project.captionWords(words), frameRate: .fps30)
            return CaptionTimelineBounds.fit(lines, in: project)
        }
        let original = lines()
        let id = try project.addCaptions(timed: original)
        XCTAssertEqual(CaptionGenerationReview.duplicate(lines(), in: project)?.id, id)
        _ = try project.setSpeed(middle.id, 2)
        let updated = lines()
        XCTAssertEqual(original.map(\.text), updated.map(\.text))
        XCTAssertEqual(original.first?.range, updated.first?.range)
        XCTAssertEqual(original.last?.range, updated.last?.range)
        XCTAssertEqual(original.flatMap(\.words).map(\.start), [t(1), t(14), t(55.994)])
        XCTAssertEqual(updated.flatMap(\.words).map(\.start), [t(1), t(11), t(55.994)])
        XCTAssertNil(CaptionGenerationReview.duplicate(updated, in: project))
    }

    func testSameLineCanHaveRevisedWordTimingWhileSmallRecognitionJitterStillMatches() throws {
        var project = Project(name: "Dialogue")
        func line(_ offset: Double) -> TimedCaption {
            TimedCaption(text: "Hi there", range: TimeRange(start: .zero, end: t(2)), words: [
                TranscribedWord(text: "Hi", start: .zero, duration: t(0.4)),
                TranscribedWord(text: "there", start: t(offset), duration: t(0.25))
            ])
        }
        let id = try project.addCaptions(timed: [line(1)])
        XCTAssertEqual(CaptionGenerationReview.duplicate([line(1.2)], in: project)?.id, id)
        XCTAssertNil(CaptionGenerationReview.duplicate([line(1.6)], in: project))
    }
}
