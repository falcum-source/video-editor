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
