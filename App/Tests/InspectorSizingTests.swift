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

    func testParameterRowsKeepTouchTargetsAndStackForLargeText() {
        for width: CGFloat in [44, 80, 88, 132, 245, 320, 390, 568, 607.5, 608, 744, 1016, 1376] {
            for large in [false, true] {
                let wide = !large && width >= 608
                let frames = InspectorSizing.parameterFrames(width: width, largeText: large) { _, _ in 44 }
                let height = frames.map(\.maxY).max()
                XCTAssertEqual(height, wide ? 44 : (width >= 88 ? 132 : 176))
                XCTAssertEqual(frames[3].width, 44)
                XCTAssertEqual(frames[3].maxX, width)
                XCTAssertEqual(frames[2].width, wide ? 212 : width)
                XCTAssertGreaterThanOrEqual(frames[1].width, wide ? 168 : width)
                for (index, frame) in frames.enumerated() {
                    XCTAssertGreaterThanOrEqual(frame.width, 44)
                    XCTAssertGreaterThanOrEqual(frame.height, 44)
                    XCTAssertGreaterThanOrEqual(frame.minX, 0)
                    XCTAssertLessThanOrEqual(frame.maxX, width)
                    for other in frames.prefix(index) { XCTAssertTrue(frame.intersection(other).isEmpty) }
                }
            }
        }
    }

    func testWrappedQualityAndAdditionalMaskStepperDoNotMoveSliderHorizontally() {
        for width: CGFloat in [132, 280, 608, 1016] {
            let basic = InspectorSizing.parameterFrames(width: width, largeText: false) { _, _ in 44 }
            let expanded = InspectorSizing.parameterFrames(width: width, largeText: false) { i, _ in
                [72, 88, 88, 44][i]
            }
            XCTAssertEqual(expanded.map(\.minX), basic.map(\.minX))
            XCTAssertEqual(expanded.map(\.width), basic.map(\.width))
            XCTAssertEqual(expanded.map(\.maxY).max(), width >= 608 ? 88 : 248)
        }
    }
}
