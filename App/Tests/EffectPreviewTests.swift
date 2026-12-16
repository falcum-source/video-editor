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

    @MainActor
    func testGlowThumbnailsRemainDistinctInTheNarrowBrowser() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let tile = UIGraphicsImageRenderer(size: CGSize(width: 56, height: 32), format: format)
        var thumbnails = Set<Data>()
        for kind in [EffectKind.glow, .radiantGlow, .outlineGlow] {
            let image = try XCTUnwrap(UIImage(named: kind.previewAsset), kind.rawValue)
            let data = tile.pngData { _ in
                image.draw(in: CGRect(x: 0, y: 0, width: 56, height: 32))
            }
            XCTAssertTrue(thumbnails.insert(data).inserted, kind.rawValue)
        }
    }
}
