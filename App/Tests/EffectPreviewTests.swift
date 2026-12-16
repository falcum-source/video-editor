import EditorCore
import UIKit
import XCTest
@testable import Editor

final class EffectPreviewTests: XCTestCase {
    @MainActor
    func testEachAvailableEffectHasADistinctWidescreenPreview() throws {
        var previews = Set<Data>()
        for kind in EffectKind.allCases {
            let image = try XCTUnwrap(UIImage(named: kind.previewAsset), kind.rawValue)
            XCTAssertEqual(image.size.width * 9, image.size.height * 16, kind.rawValue)
            let data = try XCTUnwrap(image.pngData())
            XCTAssertTrue(previews.insert(data).inserted, kind.rawValue)
        }
    }
}
