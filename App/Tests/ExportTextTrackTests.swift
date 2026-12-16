import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class ExportTextTrackTests: XCTestCase {
    private let span = TimeRange(start: .zero, duration: Time(seconds: 2))

    private func fixture() throws -> Project {
        var project = Project(name: "Interview")
        _ = try project.addCaptions([(text: "Hello", range: span)])
        _ = project.addMarker(at: Time(seconds: 1), name: "Part two")
        return project
    }

    func testRequestedTrackFailsWhenUnsupportedOrConversionFails() throws {
        let project = try fixture()
        for subtitles in [true, false] {
            let settings = ExportSettings(embedSubtitles: subtitles, embedChapters: !subtitles)
            let export = try settings.resolved(for: project)
            for supported in [false, true] {
                var attempted = false
                XCTAssertThrowsError(try ExportTextTracks.make(settings, project: project, export: export,
                    supports: { _, _ in supported }, convert: { _, _, _, _ in
                        attempted = true
                        return nil
                    })) { error in
                    let message = ExportError.message(for: error)
                    XCTAssertTrue(message.contains(subtitles ? "Embed switchable subtitles" : "Embed marker chapters"))
                    XCTAssertFalse(ExportError.canRestartAfterSuspension(error))
                }
                XCTAssertEqual(attempted, supported)
            }
        }
    }

    func testNoAutomaticSourceIsOptionalButHiddenAndDisabledTextCannotSilentlyFallBack() throws {
        var project = Project(name: "No captions")
        let media = MediaItem(name: "Take", kind: .audio, fileName: "take.wav", duration: span.duration, hasAudio: true)
        project.media = [media]
        _ = try project.insert(media: media.id, inTrack: project.audioTracks[0].id, at: .zero)
        var settings = ExportSettings(embedSubtitles: true, embedChapters: true)
        let export = try settings.resolved(for: project)
        let none = try ExportTextTracks.make(settings, project: project, export: export, supports: { _, _ in
            XCTFail("Nothing to embed")
            return false
        })
        XCTAssertTrue(none.isEmpty)

        _ = try project.addCaptions([(text: "Earlier draft", range: span)])
        let selected = try project.addCaptions([(text: "Latest", range: span)])
        let index = try XCTUnwrap(project.tracks.firstIndex { $0.id == selected })
        project.tracks[index].hidden = true
        for id in [nil, selected] as [UUID?] {
            settings.subtitleTrackID = id
            if id != nil { project.tracks[index].clips[0].isEnabled = false }
            XCTAssertThrowsError(try ExportTextTracks.make(settings, project: project, export: export,
                supports: { _, _ in XCTFail("Must not use the earlier draft"); return false })) { error in
                XCTAssertTrue(ExportError.message(for: error).contains("No enabled subtitles"))
            }
        }
    }

    func testSameStartCannotDropOneOfTwoCues() throws {
        var project = Project(name: "Overlapping titles")
        let track = try project.addCaptions([(text: "One", range: span),
                                            (text: "Two", range: TimeRange(start: span.end, duration: span.duration))])
        let i = try XCTUnwrap(project.tracks.firstIndex { $0.id == track })
        project.tracks[i].clips[1].start = .zero
        let settings = ExportSettings(embedSubtitles: true)
        let export = try settings.resolved(for: project)
        XCTAssertThrowsError(try ExportTextTracks.make(settings, project: project, export: export,
            supports: { _, _ in XCTFail("Reject before writing"); return false })) { error in
            XCTAssertTrue(ExportError.message(for: error).contains("start together"))
        }
    }

    func testLongCuesCannotBeSilentlyTruncatedByTimedText() throws {
        var project = Project(name: "Long cue")
        _ = try project.addCaptions([(text: String(repeating: "é", count: 32_768), range: span)])
        let settings = ExportSettings(embedSubtitles: true)
        let export = try settings.resolved(for: project)
        XCTAssertThrowsError(try ExportTextTracks.make(settings, project: project, export: export,
            supports: { _, _ in true }, convert: { _, _, _, _ in
                XCTFail("Reject before encoding")
                return nil
            })) { error in
            XCTAssertTrue(ExportError.message(for: error).contains("too long"))
        }
    }
}
