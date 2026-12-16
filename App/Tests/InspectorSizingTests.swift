import Foundation
import XCTest
@testable import Editor

final class InspectorSizingTests: XCTestCase {
    func testStudioWidthsKeepMoveBypassRemoveAndPrimaryKeysOnOneRow() {
        for width in stride(from: CGFloat(132), through: 245, by: 0.5) {
            let inset = InspectorSizing.inset(width: width)
            let inner = width - 2 * inset
            XCTAssertGreaterThanOrEqual(inner, 3 * 44)
            XCTAssertLessThanOrEqual(inset, 8)
            XCTAssertGreaterThanOrEqual(inset, 0)
            XCTAssertTrue(InspectorSizing.navigation(width: inner).allSatisfy { $0.minY == 0 })
        }
    }

    func testNestedMaskAndColourNavigationKeepAllThreeButtonsInBounds() {
        for width in stride(from: CGFloat(44), through: 245, by: 0.5) {
            let frames = InspectorSizing.navigation(width: width)
            XCTAssertEqual(frames.count, 3)
            let bounds = frames.reduce(CGRect.null) { $0.union($1) }
            XCTAssertLessThanOrEqual(bounds.width, width)
            XCTAssertEqual(bounds.height, width >= 132 ? 44 : (width >= 88 ? 88 : 132))
            for (index, button) in frames.enumerated() {
                XCTAssertEqual(button.size, CGSize(width: 44, height: 44))
                XCTAssertGreaterThanOrEqual(button.minX, 0)
                for previous in frames.prefix(index) {
                    XCTAssertFalse(previous.insetBy(dx: 1, dy: 1).intersects(button))
                }
            }
            XCTAssertEqual(frames[1].midX, bounds.midX)
            if width >= 88 { XCTAssertLessThan(frames[0].midX, frames[2].midX) }
        }
    }
}
