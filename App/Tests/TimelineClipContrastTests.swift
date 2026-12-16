import UIKit
import XCTest
@testable import Editor

final class TimelineClipContrastTests: XCTestCase {
    @MainActor
    func testSelectionKeylineAndShortClipColourSurviveZoom() throws {
        let clip = TimelineClip(frame: CGRect(x: 0, y: 0, width: 44, height: 66))
        clip.isSelected = true
        XCTAssertEqual(clip.layer.borderWidth, 2)
        let edge = try XCTUnwrap(clip.layer.sublayers?.first { $0.borderWidth == 1 })
        XCTAssertEqual(edge.frame, clip.bounds.insetBy(dx: 2, dy: 2))
        XCTAssertFalse(edge.isHidden)

        clip.frame.size.width = 2
        clip.setNeedsLayout()
        clip.layoutIfNeeded()
        XCTAssertTrue(edge.isHidden)
        clip.isSelected = false
        XCTAssertEqual(clip.layer.borderWidth, 0)

        clip.frame.size.width = 44
        clip.setNeedsLayout()
        clip.layoutIfNeeded()
        XCTAssertEqual(clip.layer.borderWidth, 1)
        XCTAssertTrue(edge.isHidden)
        clip.isSelected = true
        XCTAssertFalse(edge.isHidden)
    }
}
