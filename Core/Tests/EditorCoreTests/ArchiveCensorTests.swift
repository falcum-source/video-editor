import XCTest
@testable import EditorCore

final class ArchiveCensorTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    func testTrimmingThroughReversedSpeechDiscardsSamplesAndKeepsWordEditable() throws {
        for backwards in [false, true] {
            var project = Project(name: "Interview")
            project.settings.frameRate = .fps30
            var media = MediaItem(name: "Recording", kind: .audio, fileName: "original.mov",
                                  duration: t(8), hasAudio: true)
            media.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
            project.media = [media]
            let clip = try project.insert(media: media.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
            let words = [1.5, 3, 5.5].map { TranscriptWord(text: "secret", start: t($0), duration: t(1)) }
            let file = Transcript(mediaID: media.id, locale: "en", words: words)
            let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
            let route = [media.id: [1]]
            let hits = project.censorHits([media.id: file], cleanup: rules, sourceStreams: route)
            let pcm = WordCensor.encode([0.1, -0.5, 0.9, -0.7], reverse: true)
            try project.autoCensor([media.id: file], choices: Dictionary(uniqueKeysWithValues: hits.map { ($0.id, .reverse) }),
                                   cleanup: rules, pitch: 880, level: 0.5,
                                   replacements: Dictionary(uniqueKeysWithValues: hits.map { ($0.id, [1: pcm]) }),
                                   sourceStreams: route)
            if backwards { try project.setReversed(clip.id, true) }
            try project.trimStart(clip.id, to: t(2))
            try project.trimEnd(clip.id, to: t(6))
            let before = try XCTUnwrap(project.clip(clip.id))
            let range = try XCTUnwrap(project.usedMediaRanges(handle: .zero)[media.id])
            let archived = project.trimmingMedia([media.id: MediaTrim(range: range, fileName: "trim.mov")])
            var reopened = try ProjectFile.decode(ProjectFile.encode(archived))
            let after = try XCTUnwrap(reopened.clip(clip.id))
            let edits = try XCTUnwrap(after.censors)
            let saved = [media.id: file.trimmed(to: range)]
            XCTAssertEqual(edits.map(\.source), saved[media.id]?.words.map(\.range))
            XCTAssertEqual(edits.map(\.stream), [1, 1, 1])
            XCTAssertEqual(edits.map(\.sound), [.mute, .reverse, .mute])
            XCTAssertEqual(edits.map(\.replacement), [nil, pcm, nil])
            XCTAssertEqual(edits.map { $0.interval(in: after) }, before.censors?.map { $0.interval(in: before) })
            XCTAssertEqual(before.censors?.map(\.replacement), [pcm, pcm, pcm])
            let hit = try XCTUnwrap(reopened.censorHits(saved, cleanup: rules, sourceStreams: route).first)
            try reopened.autoCensor(saved, choices: [hit.id: .bleep], cleanup: rules, pitch: 700, level: 0.3,
                                    sourceStreams: route)
            let changed = try XCTUnwrap(reopened.clip(clip.id)?.censors)
            XCTAssertEqual(changed.count, 3)
            XCTAssertEqual(changed.first { $0.interval(in: after) == hit.range }?.sound, .bleep)
        }
    }
}
