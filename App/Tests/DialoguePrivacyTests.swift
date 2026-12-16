import EditorCore
import Foundation
import XCTest
#if canImport(CoreImage)
import CoreGraphics
import CoreImage
#endif
@testable import Editor

final class DialoguePrivacyTests: XCTestCase {
    private func fixture(_ text: String, start: Double, duration: Double, mode: ProfanityFilter, saved: Bool)
        throws -> (CaptionGeneration, [UUID: Transcript], [TranscribedWord]) {
        var project = Project(name: "Interview", settings: ProjectSettings(frameRate: .fps30))
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "tone.wav", duration: Time(seconds: 2), hasAudio: true)
        project.media = [mic]
        _ = try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero)
        let heard = [TranscribedWord(text: text, start: Time(seconds: start), duration: Time(seconds: duration), speaker: 1)]
        let revised = TranscriptWord(text: text, start: Time(seconds: start), duration: Time(seconds: duration), speaker: 1)
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [revised], speakers: ["Host", "Guest"])]
        var style = GameDialogue.preset.style
        style.cleanup = CaptionCleanup(profanity: mode, extraProfanity: ["secret"])
        return (CaptionGeneration(project: project, path: [], style: style, previous: [], files: saved ? files : nil),
                files, heard)
    }

    private func checkMasked(_ p: Project, expected: String) throws {
        let reopened = try ProjectFile.decode(ProjectFile.encode(p))
        let track = try XCTUnwrap(reopened.captionTracks.first)
        let title = try XCTUnwrap(track.clips.first?.title)
        XCTAssertEqual(title.text, expected)
        XCTAssertEqual(title.displayText, expected.uppercased())
        XCTAssertEqual(title.words.map(\.text).joined(separator: " "), expected)
        XCTAssertEqual(title.words.last?.speaker, 1)
        XCTAssertEqual(reopened.media.filter { $0.kind == .title }.map(\.name), [expected])
        XCTAssertEqual(try reopened.captionTrackWords(trackID: track.id).map(\.word.text).joined(separator: " "), expected)
        let translation = try XCTUnwrap(CaptionTranslationRequest(project: reopened, trackID: track.id))
        XCTAssertEqual(translation.lines.map(\.text), [expected])
        for styled in [false, true] {
            let cues = CaptionExport.cues(in: reopened, trackID: track.id,
                                           window: TimeRange(start: .zero, duration: reopened.duration),
                                           keepStyling: styled, speakerNames: [1: "Guest"])
            XCTAssertEqual(cues.count, 1)
            for format in SubtitleFormat.allCases {
                let output = SubtitleWriter.text(cues, format: format)
                XCTAssertFalse(output.lowercased().contains("secret"))
                XCTAssertTrue(output.contains("*****"))
            }
        }
    }

    func testMaskAndHideCoverWholeRecognitionSegmentsAndManualCorrections() throws {
        for saved in [false, true] {
            for mode in [ProfanityFilter.mask, .hide] {
                let (request, files, heard) = try fixture("my secret!", start: 0.5, duration: 0.5, mode: mode, saved: saved)
                var raw = heard
                if saved { raw[0].text = "uncorrected" }
                let output = try request.prepare(heard: raw)
                try checkMasked(output.project, expected: mode == .mask ? "my s*****!" : "my ******!")
                XCTAssertEqual(request.files?.values.first?.words.first?.text, saved ? "my secret!" : nil)
                if saved {
                    let id = try XCTUnwrap(files.keys.first)
                    var corrected = files
                    corrected[id]?.words[0].text = "my correction!"
                    XCTAssertFalse(request.isCurrent(in: request.project, path: [], transcripts: corrected))
                    XCTAssertFalse(request.isCurrent(in: request.project, path: [UUID()], transcripts: files))
                    XCTAssertFalse(request.isCurrent(in: request.project, path: [], transcripts: [:]))
                }
            }
        }
    }

    func testLaterAutoCensorCatchesSubframeWordsBeforeAfterAndAtFinalFrame() throws {
        for saved in [false, true] {
            for start in [0.99, 1.01, 1.99] {
                let (request, files, heard) = try fixture("secret!", start: start, duration: 0.005, mode: .off, saved: saved)
                let original = try request.prepare(heard: heard).project
                let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["secret"])
                let hit = try XCTUnwrap(original.censorHits(files, cleanup: rules).first)
                var applied = original
                try applied.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 0.2)
                CensorReview.syncCaptionNames(from: original, to: &applied)
                try checkMasked(applied, expected: "******!")
                let clip = try XCTUnwrap(applied.captionTracks.first?.clips.first)
                let title = try XCTUnwrap(clip.title)
                let state = GameDialogue.frame(title, at: .zero, clipDuration: clip.duration, frameDuration: applied.settings.frameRate.frame)
                XCTAssertEqual(state.words.first?.opacity, 1)
                XCTAssertEqual(original.captionTracks.first?.clips.first?.title?.text, "secret!")
            }
        }
    }

    #if canImport(CoreImage)
    func testWarmPreviewAndExportDoNotReuseTheUnmaskedTitleBitmap() throws {
        let (request, _, heard) = try fixture("secret!", start: 0.5, duration: 0.2, mode: .hide, saved: true)
        let p = try request.prepare().project
        let masked = try XCTUnwrap(p.captionTracks.first?.clips.first?.title)
        var original = masked
        original.text = heard[0].text
        original.words[0].text = heard[0].text
        let size = CGSize(width: 640, height: 360)
        func pixels(_ renderer: TitleRenderer, _ title: TitleContent, preview: Bool) throws -> Data {
            let image = try XCTUnwrap(renderer.image(title, size: size, preview: preview) { TitleFrameState() })
            var data = Data(count: 640 * 360 * 4)
            data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                guard let address = bytes.baseAddress else { return }
                ColorFrames.context.render(image, toBitmap: address, rowBytes: 640 * 4,
                                           bounds: CGRect(origin: .zero, size: size), format: .RGBA8,
                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            }
            return data
        }
        let warm = TitleRenderer()
        let old = try pixels(warm, original, preview: true)
        let expected = try pixels(TitleRenderer(), masked, preview: false)
        XCTAssertNotEqual(old, expected)
        XCTAssertEqual(try pixels(warm, masked, preview: true), expected)
        XCTAssertEqual(try pixels(warm, masked, preview: false), expected)
    }
    #endif
}
