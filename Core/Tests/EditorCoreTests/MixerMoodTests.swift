import XCTest
@testable import EditorCore

final class MixerMoodTests: XCTestCase {
    func testSwitchEveryMoodOnMasterBusAndTrackWithoutLosingKeysOrBypass() throws {
        var project = Project(name: "Room", settings: ProjectSettings(frameRate: .ntsc30))
        let bus = project.addSubmix(name: "Dialogue")
        for strip in [MixStrip.master, .submix(bus.id), .track(project.audioTracks[0].id)] {
            let other = try project.addMixEffect(.equalizer, to: strip)
            let mood = try project.addMixEffect(.mood, to: strip)
            let end = project.settings.frameRate.time(ofFrame: 31)
            try project.setMixEffectEnabled(mood.id, in: strip, false)
            try project.setMixEffectKeyframing(true, parameter: "amount", of: mood.id, in: strip, at: .zero)
            try project.setMixEffectParameter("amount", of: mood.id, in: strip, to: 0.3, at: end)
            var expected = try XCTUnwrap(project.mixEffects(strip).last)
            for value in SoundMood.allCases {
                try project.setMixMood(value, of: mood.id, in: strip)
                expected.mood = value
                XCTAssertEqual(project.mixEffects(strip), [other, expected])
            }
            let before = project
            XCTAssertThrowsError(try project.setMixMood(.cave, of: other.id, in: strip))
            XCTAssertThrowsError(try project.setMixMood(.alien, of: UUID(), in: strip))
            XCTAssertEqual(project, before)
        }
        XCTAssertEqual(project.problems(), [])
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(project)), project)
    }
}
