import XCTest
@testable import Editor

final class CaptionLanguageSearchTests: XCTestCase {
    func testSearchKeepsRegionsAndAvailabilityWhenFiltering() {
        let global = RecognitionLanguage(id: "fr-CA", name: "Français (Canada)", onDevice: false)
        let local = RecognitionLanguage(id: "fr-FR", name: "Français (France)", onDevice: true)
        let other = RecognitionLanguage(id: "nl-BE", name: "Nederlands (België)", onDevice: true)
        let languages = [global, local, other]
        func results(_ text: String, privateOnly: Bool = true) -> [RecognitionLanguage] {
            CaptionLanguageSearch.results(in: languages, query: text, privateOnly: privateOnly)
        }
        XCTAssertEqual(results("  "), [local, other, global])
        XCTAssertEqual(results("FRANCAIS"), [local, global])
        XCTAssertEqual(results(" fr_ca "), [global])
        XCTAssertEqual(results("France"), [local])
        XCTAssertEqual(results("fr", privateOnly: false), [global, local])
        XCTAssertEqual(results("", privateOnly: false), languages)
        XCTAssertTrue(results("zzzz").isEmpty)
    }
}
