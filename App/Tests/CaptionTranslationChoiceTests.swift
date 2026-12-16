import Foundation
import XCTest
@testable import Editor

final class CaptionTranslationChoiceTests: XCTestCase {
    private let english = Locale.Language(identifier: "en")
    private let french = Locale.Language(identifier: "fr")
    private let spanish = Locale.Language(identifier: "es")

    func testRequiresTwoDistinctLanguagesAndAnAvailablePair() throws {
        var choice = CaptionTranslationChoice()
        XCTAssertNil(choice.action)
        choice.source = english
        XCTAssertNil(choice.pair)
        choice.target = english
        let same = try XCTUnwrap(choice.pair)
        choice.received(.ready, for: same)
        XCTAssertTrue(choice.sameLanguage)
        XCTAssertNil(choice.action)
        choice.target = french
        XCTAssertNil(choice.action)
        let pair = try XCTUnwrap(choice.pair)
        choice.received(.unsupported, for: pair)
        XCTAssertNil(choice.action)
        choice.received(.unavailable, for: pair)
        XCTAssertNil(choice.action)
        choice.received(.needsDownload, for: pair)
        XCTAssertEqual(choice.action, "Download & translate")
        XCTAssertTrue(choice.explanation.contains("download"))
        choice.received(.ready, for: pair)
        XCTAssertEqual(choice.action, "Translate")
        XCTAssertTrue(choice.explanation.contains("offline"))
    }

    func testSwitchingEitherSideDiscardsEarlyAndLateResults() throws {
        var choice = CaptionTranslationChoice()
        choice.source = english
        choice.target = french
        let first = try XCTUnwrap(choice.pair)
        choice.received(.ready, for: first)
        choice.source = spanish
        XCTAssertNil(choice.action)
        choice.received(.ready, for: first)
        XCTAssertNil(choice.action)
        let second = try XCTUnwrap(choice.pair)
        choice.received(.needsDownload, for: second)
        choice.received(.ready, for: first)
        XCTAssertEqual(choice.status, .needsDownload)
        choice.target = english
        XCTAssertNil(choice.action)
        choice.target = french
        XCTAssertNil(choice.action)
    }
}
