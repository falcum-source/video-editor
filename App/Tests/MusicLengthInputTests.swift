import EditorCore
import XCTest
@testable import Editor

final class MusicLengthInputTests: XCTestCase {
    private let us = Locale(identifier: "en_US")

    func testReadsLocalizedSecondsAndRejectsPartialPastes() {
        let target = MusicRemixTarget.duration(Time(seconds: 1.5))
        XCTAssertEqual(MusicLengthInput.target(" 1.5 ", locale: us), target)
        XCTAssertEqual(MusicLengthInput.target("1,5", locale: Locale(identifier: "fr_FR")), target)
        XCTAssertEqual(MusicLengthInput.target("١٫٥", locale: Locale(identifier: "ar_SA")), target)
        XCTAssertEqual(MusicLengthInput.target("86400", locale: us), .duration(Time(seconds: 86_400)))
        for text in ["", " ", "0", "-2", "1:30", "1.5s", "1,5", "1..3", "1e2", "NaN", "86400.01"] {
            XCTAssertNil(MusicLengthInput.target(text, locale: us), text)
        }
    }

    func testTwoFrameBoundaryAndTargetSpecificGuidance() throws {
        for rate in [FrameRate.ntsc30, .fps60, FrameRate(120)] {
            var project = Project(name: "Intro", settings: ProjectSettings(frameRate: rate))
            let media = MediaItem(name: "Song", kind: .audio, fileName: "clip.m4a",
                                  duration: Time(seconds: 12), hasAudio: true)
            let clip = Clip(mediaID: media.id, start: rate.time(ofFrame: 3), duration: rate.floor(media.duration))
            project.media = [media]
            project.tracks[1].clips = [clip]
            let brief = try XCTUnwrap(MusicLengthInput.target("0.008", locale: us))
            XCTAssertThrowsError(try project.musicRemixRange(of: clip.id, target: brief)) {
                XCTAssertEqual($0 as? MusicRemixError, .noTarget)
            }
            let valid = MusicRemixTarget.duration(rate.time(ofFrame: 2))
            let result = try project.musicRemixRange(of: clip.id, target: valid)
            XCTAssertEqual(result.duration, rate.time(ofFrame: 2))
            func message(_ target: MusicRemixTarget?) -> String {
                MusicLengthInput.missingRange(for: target, rate: rate, locale: us)
            }
            XCTAssertTrue(message(brief).contains("two frames"))
            XCTAssertTrue(message(.videoEnd).contains("video"))
            XCTAssertTrue(message(.endingAt(.zero)).contains("playhead"))
            XCTAssertTrue(message(.marks).contains("In and Out"))
            XCTAssertTrue(message(nil).contains("86400"))
        }
    }
}
