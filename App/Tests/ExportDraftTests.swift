import EditorCore
import XCTest
@testable import Editor

final class ExportDraftTests: XCTestCase {
    func testPlatformPresetsKeepTargets() throws {
        for preset in PlatformPreset.all {
            let draft = ExportDraft(preset.settings, project: ProjectSettings())
            XCTAssertEqual(try draft.settings(), preset.settings, preset.id)
        }
    }

    func testSilentOutputKeepsTheOriginalExportSettings() throws {
        let size = ProjectSettings(width: 720, height: 1280, frameRate: .fps24)
        var project = Project(name: "Practice", settings: size)
        let video = MediaItem(name: "Trip", kind: .video, fileName: "Trip.mp4",
                              duration: FrameRate.fps24.time(ofFrame: 180), width: 720, height: 1280, frameRate: .fps24)
        project.media.append(video)
        let clip = try project.insert(media: video.id, inTrack: project.videoTracks[0].id, at: .zero)
        try project.split(clip.id, at: Time(seconds: 2.5))
        let first = try XCTUnwrap(project.videoTracks[0].clips.first)
        var draft = ExportDraft(project: size)
        draft.loudness = .broadcast
        for audio in [ExportAudio.aac(.kbps256), .pcm, .none] {
            draft.audio = audio
            for range in [ExportRange.whole, .clip(first.id)] {
                let settings = try draft.settings(range: range)
                var expected = try settings.resolved(for: project)
                expected.audio = .none
                XCTAssertEqual(try ExportDraft.output(settings, for: project), expected)
                XCTAssertEqual(try draft.settings(range: range), settings)
            }
        }
        // A hidden picture may still play its own audio outside the selected clip.
        project.media[0].hasAudio = true
        project.tracks[0].hidden = true
        project.tracks[0].clips[0].muted = true
        draft.audio = .aac(.kbps256)
        let selection = try draft.settings(range: .clip(first.id))
        XCTAssertEqual(try ExportDraft.output(selection, for: project), try selection.resolved(for: project))
    }

    func testHDRAndTargetValidation() throws {
        var draft = ExportDraft(project: ProjectSettings())
        draft.dynamicRange = .hlg
        draft.loudness = .broadcast
        draft.capEnabled = true
        for invalid in ["", "-1", "nan", "inf", "1e25"] {
            draft.capMB = invalid
            XCTAssertThrowsError(try draft.settings())
        }
        draft.capMB = "25,5"
        let settings = try draft.settings()
        XCTAssertEqual(settings.sizeTarget?.bytes, 25_500_000)
        XCTAssertEqual(settings.dynamicRange, .hlg)
        XCTAssertEqual(settings.loudnessTarget, .broadcast)
        draft.audio = .none
        XCTAssertNil(try draft.settings().loudnessTarget)
    }
}
