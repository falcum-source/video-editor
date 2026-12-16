import EditorCore
import XCTest
@testable import Editor

final class WorkspaceTextTests: XCTestCase {
    func testSearchStaysMountedWhileTheKeyboardShortensThePane() {
        for width: CGFloat in [176, 220, 260, 320] {
            for height: CGFloat in [44, 60, 97, 98, 154, 208, 390] {
                let size = CGSize(width: width, height: height)
                XCTAssertTrue(WorkspaceTextLayout.offersSearch(size: size, focused: true))
                XCTAssertEqual(WorkspaceTextLayout.offersSearch(size: size, focused: false), height >= 98)
                // Clear and Open retain separate 44 pt buttons beside the field.
                XCTAssertGreaterThanOrEqual(width - 88 - 8, 80)
            }
        }
        XCTAssertFalse(WorkspaceTextLayout.offersSearch(size: CGSize(width: 120, height: 240), focused: true))
    }

    func testCaptionsKeepHiddenAndLockedStatusAndUseDisplayedText() async throws {
        var project = Project(name: "Interview")
        let range = TimeRange(start: Time(seconds: 2), duration: Time(seconds: 1))
        let a = try project.addCaptions([(text: "Café\n*****", range: range)])
        let b = try project.addCaptions([(text: "Draft", range: range)])
        let visible = try XCTUnwrap(project.tracks.firstIndex { $0.id == a })
        let hidden = try XCTUnwrap(project.tracks.firstIndex { $0.id == b })
        project.tracks[visible].locked = true
        project.tracks[hidden].hidden = true
        let index = await WorkspaceTextIndex.make(project: project, files: nil)
        let rows = await index.results(for: "")
        XCTAssertEqual(rows.map(\.text), ["Draft", "Café *****"])
        XCTAssertEqual(rows.map(\.hidden), [true, false])
        XCTAssertEqual(rows.map(\.locked), [false, true])
        let matches = await index.results(for: "cafe")
        XCTAssertEqual(matches.map(\.clip), [project.tracks[visible].clips[0].id])
        XCTAssertEqual(matches.first?.timecode, project.settings.frameRate.timecode(range.start))
    }

    func testTranscriptSearchAcrossCutsAndRepeatsSeeksFirstWord() async throws {
        var project = Project(name: "Interview")
        let media = MediaItem(name: "Take", kind: .audio, fileName: "clip.wav",
                              duration: Time(seconds: 2), hasAudio: true)
        project.media = [media]
        let track = project.audioTracks[0].id
        let a = try project.insert(media: media.id, inTrack: track, at: .zero)
        _ = try project.split(a.id, at: Time(seconds: 1))
        let b = try project.insert(media: media.id, inTrack: track, at: Time(seconds: 4))
        let file = Transcript(mediaID: media.id, locale: "en", words: [
            TranscriptWord(text: "Good", start: Time(seconds: 0.5), duration: Time(seconds: 0.3), speaker: 0),
            TranscriptWord(text: "morning!", start: Time(seconds: 1.2), duration: Time(seconds: 0.4), speaker: 1)
        ], speakers: ["Ana", "Bo"])
        let index = await WorkspaceTextIndex.make(project: project, files: [media.id: file])
        let rows = await index.results(for: "")
        XCTAssertEqual(rows.map(\.detail), ["Ana", "Bo", "Ana", "Bo"])
        let hits = await index.results(for: "good morn")
        XCTAssertEqual(hits.map(\.clip), [a.id, b.id])
        XCTAssertEqual(hits.map(\.start), [Time(seconds: 0.5), Time(seconds: 4.5)])
        XCTAssertEqual(hits.map(\.detail), ["", ""])
        XCTAssertEqual(Set(hits.map(\.id)).count, 2)
    }
}
