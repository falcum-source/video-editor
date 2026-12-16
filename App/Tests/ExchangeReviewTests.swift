import EditorCore
import XCTest
@testable import Editor

final class ExchangeReviewTests: XCTestCase {
    func testSameNameSubtitleSharesDoNotReplaceEachOther() throws {
        let a = try CaptionExport.write("s*****", name: "Talk", format: .srt)
        defer { try? FileManager.default.removeItem(at: a.deletingLastPathComponent()) }
        let b = try CaptionExport.write("Private", name: "Talk", format: .srt)
        defer { try? FileManager.default.removeItem(at: b.deletingLastPathComponent()) }
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.lastPathComponent, "Talk.srt")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "s*****")
        CaptionExport.finishSharing(a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "Private")
    }

    func testHiddenOriginalRequiresExplicitSelectionAndNeverFallsBack() throws {
        var p = Project(name: "Interview")
        let range = TimeRange(start: .zero, duration: Time(seconds: 2))
        let visible = try p.addCaptions([(text: "s*****", range: range)])
        let draft = try p.addCaptions([(text: "Private", range: range)])
        let top = try XCTUnwrap(p.tracks.firstIndex { $0.id == draft })
        p.tracks[top].hidden = true
        XCTAssertNil(CaptionExport.selection(in: p.subtitleSourceTracks, explicit: nil))
        XCTAssertNil(CaptionExport.selection(in: p.subtitleSourceTracks, explicit: UUID()))
        XCTAssertTrue(CaptionExport.cues(in: p, options: SubtitleOptions()).isEmpty)
        XCTAssertTrue(CaptionExport.cues(in: p, trackID: nil, window: range).isEmpty)
        XCTAssertEqual(CaptionExport.cues(in: p, trackID: visible, window: range).map(\.text), ["s*****"])
        XCTAssertEqual(CaptionExport.cues(in: p, trackID: draft, window: range).map(\.text), ["Private"])
    }

    func testTrimAndRepeatedMaskedWordsMatchBothSubtitleClocksAndXML() throws {
        var p = Project(name: "Private edit")
        let lines = ["s*****", "Disabled", "Encore", "Encore"].enumerated().map {
            (text: $0.element, range: TimeRange(start: Time(seconds: Double($0.offset)), duration: Time(seconds: 1)))
        }
        let id = try p.addCaptions(lines)
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[t].clips[1].isEnabled = false
        let range = TimeRange(start: Time(seconds: 0.5), end: Time(seconds: 3.5))
        let cues = CaptionExport.cues(in: p, options: SubtitleOptions(trackID: id, range: .range(range)))
        XCTAssertEqual(cues.map(\.text), ["s*****", "Encore", "Encore"])
        XCTAssertEqual(cues.map { $0.range.start.seconds }, [0, 1.5, 2.5])
        XCTAssertEqual(cues.map { $0.range.end.seconds }, [0.5, 2.5, 3])
        let embedded = CaptionExport.cues(in: p, trackID: id, window: range)
        XCTAssertEqual(embedded.map { $0.range.start }, cues.map { $0.range.start + range.start })
        XCTAssertEqual(embedded.map { $0.range.end }, cues.map { $0.range.end + range.start })
        for format in [SubtitleFormat.srt, .webVTT] {
            let text = SubtitleWriter.text(cues, format: format)
            XCTAssertTrue(text.contains("s*****"))
            XCTAssertFalse(text.contains("Disabled"))
            XCTAssertEqual(text.components(separatedBy: "Encore").count, 3)
            XCTAssertTrue(text.contains(format == .srt ? "00:00:02,500 --> 00:00:03,000"
                                                        : "00:00:02.500 --> 00:00:03.000"))
        }
        for format in [ExchangeFormat.fcpxml, .xmeml] {
            var copy = p
            var review = ExchangeReview()
            review.prepare(&copy, format: format)
            XCTAssertTrue(review.omittedDisabled)
            let output = ExchangeExporter.export(copy, format: format)
            XCTAssertFalse(output.text.contains("Disabled"))
            XCTAssertTrue(output.text.contains("s*****"))
            let back = try ProjectImporter.importProject(data: output.data, fileName: output.fileName)
            let clips = back.project.videoTracks.flatMap(\.clips).filter { $0.title != nil }
            XCTAssertEqual(clips.compactMap { $0.title?.text }, ["s*****", "Encore", "Encore"])
            XCTAssertEqual(clips.map(\.range), [lines[0].range, lines[2].range, lines[3].range])
        }
        XCTAssertEqual(p.tracks[t].clips.count, 4)
    }

    func testRemovingSoundDoesNotRestoreLinkedMicrophoneOrPromoteAnotherTrack() throws {
        let item = MediaItem(name: "Camera", kind: .video, fileName: "voice.mov", duration: Time(seconds: 5),
                             width: 1920, height: 1080, hasAudio: true)
        var p = Project(name: "Mix")
        p.media = [item]
        try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero)
        let video = try XCTUnwrap(p.videoTracks.first?.clips.first)
        let sound = try XCTUnwrap(p.linkedSound(of: video))
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.clips.contains(sound) })
        p.tracks[i].clips[0].isEnabled = false
        p.nested.append(NestedSequence(name: "Duplicate", tracks: p.tracks))
        for format in [ExchangeFormat.fcpxml, .xmeml, .edl] {
            var copy = p
            var review = ExchangeReview()
            review.prepare(&copy, format: format)
            for tracks in [copy.tracks, copy.nested[0].tracks] {
                XCTAssertEqual(tracks.map(\.id), p.tracks.map(\.id))
                XCTAssertTrue(tracks[i].clips.isEmpty)
                XCTAssertTrue(tracks.flatMap(\.clips).first { $0.id == video.id }?.muted == true)
            }
            let output = ExchangeExporter.export(copy, format: format)
            if format == .fcpxml { XCTAssertTrue(output.text.contains("srcEnable=\"video\"")) }
            XCTAssertEqual(output.media.map(\.mediaID), [item.id])
            XCTAssertNotNil(review.disclosure(media: .all, referencesFiles: true))
            XCTAssertNotNil(review.disclosure(media: .trimmed, referencesFiles: true))
        }
    }

    func testEditableXMLKeepsHiddenContentBehindDisclosureWhileEDLLeavesItOut() throws {
        var p = Project(name: "Talk")
        let range = TimeRange(start: .zero, duration: Time(seconds: 2))
        let id = try p.addCaptions([(text: "Hidden draft", range: range)])
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[i].hidden = true
        let mic = MediaItem(name: "Unused mic", kind: .audio, fileName: "mic.wav", duration: range.duration)
        p.media.append(mic)
        let mute = Track(kind: .audio, name: "Muted", clips: [Clip(mediaID: mic.id, start: .zero, duration: range.duration)],
                         muted: true)
        p.tracks.append(mute)
        for format in [ExchangeFormat.fcpxml, .xmeml, .edl] {
            var copy = p
            var review = ExchangeReview()
            review.prepare(&copy, format: format)
            let output = ExchangeExporter.export(copy, format: format)
            XCTAssertEqual(copy.tracks.map(\.id), p.tracks.map(\.id))
            if format == .edl {
                XCTAssertTrue(review.omittedMutedOrHidden)
                XCTAssertTrue(output.media.isEmpty)
                XCTAssertTrue(copy.track(id)?.clips.isEmpty == true)
            } else {
                XCTAssertEqual(copy, p)
                XCTAssertTrue(output.text.contains("Hidden draft"))
                XCTAssertEqual(output.media.map(\.mediaID), [mic.id])
                XCTAssertTrue(review.hasHiddenContent)
                XCTAssertNotNil(review.disclosure(media: .none, referencesFiles: true))
            }
        }
    }

    func testBleepedAudioRequiresReviewEvenForTimelineOnly() throws {
        var p = Project(name: "Recording")
        let item = MediaItem(name: "Microphone", kind: .audio, fileName: "voice.wav",
                             duration: Time(seconds: 2), hasAudio: true)
        p.media = [item]
        try p.insert(media: item.id, inTrack: p.audioTracks[0].id, at: .zero)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 0.2), duration: Time(seconds: 0.4))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup).first)
        try p.autoCensor(files, choices: [hit.id: .bleep], cleanup: cleanup, pitch: 440, level: 0.2)
        for format in [ExchangeFormat.fcpxml, .xmeml, .edl] {
            var copy = p
            var review = ExchangeReview()
            review.prepare(&copy, format: format)
            let output = ExchangeExporter.export(copy, format: format)
            XCTAssertEqual(output.media.map(\.projectFileName), ["voice.wav"])
            for mode in [ArchiveMediaMode.none, .all, .trimmed] {
                let notice = try XCTUnwrap(review.disclosure(media: mode, referencesFiles: true))
                XCTAssertTrue(notice.contains("Bleeps"))
                XCTAssertFalse(notice.contains(word.text))
            }
        }
    }
}
