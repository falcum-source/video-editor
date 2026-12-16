import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialogueSubjectRegionTests: XCTestCase {
    func testDrawBothWaysInLandscapeAndPortrait() {
        for size in [CGSize(width: 640, height: 360), CGSize(width: 360, height: 640)] {
            let top = CGPoint(x: size.width * 0.2, y: size.height * 0.1)
            let bottom = CGPoint(x: size.width * 0.4, y: size.height * 0.5)
            for (start, end) in [(top, bottom), (bottom, top)] {
                var region = DialogueSubjectRegion()
                XCTAssertFalse(region.selected)
                region.drag(from: start, to: end, size: size, initial: DialogueSubjectRegion())
                XCTAssertTrue(region.selected)
                XCTAssertEqual(region.box.centerX, -0.2, accuracy: 1e-8)
                XCTAssertEqual(region.box.centerY, -0.2, accuracy: 1e-8)
                XCTAssertEqual(region.box.width, 0.2, accuracy: 1e-8)
                XCTAssertEqual(region.box.height, 0.4, accuracy: 1e-8)
                XCTAssertEqual(region.box.lowerLeft.y, 0.5, accuracy: 1e-8)
            }
        }
    }

    func testAccessiblePositionActionsReachEitherHeadAndStayInsideFrame() {
        for direction in [-1.0, 1.0] {
            var region = DialogueSubjectRegion()
            region.change(\.centerX, to: 0)
            region.change(\.centerY, to: 0)
            XCTAssertTrue(region.selected)
            for _ in 0..<5 { region.change(\.centerX, to: region.box.centerX + direction * 0.05) }
            XCTAssertEqual(region.box.centerX, direction * 0.25, accuracy: 1e-8)
            for _ in 0..<30 { region.change(\.centerY, to: region.box.centerY + direction * 0.05) }
            XCTAssertEqual(abs(region.box.centerY) + region.box.height / 2, 0.5, accuracy: 1e-8)
        }
    }

    func testDragStaysAnchoredAndResizeStaysInsidePicture() {
        let size = CGSize(width: 400, height: 200)
        let head = CGPoint(x: 100, y: 100)
        var region = DialogueSubjectRegion()
        region.drag(from: head, to: head, size: size, initial: DialogueSubjectRegion())
        XCTAssertEqual(region.box.centerX, -0.25)
        let start = region
        for x in [200, 250, 300] {
            region.drag(from: CGPoint(x: 98, y: 100), to: CGPoint(x: x, y: 100), size: size, initial: start)
            XCTAssertEqual(region.box.centerX, Double(x + 2) / 400 - 0.5, accuracy: 1e-8)
            XCTAssertEqual(region.box.width, start.box.width)
        }
        region.drag(from: head, to: CGPoint(x: 800, y: -80), size: size, initial: start)
        XCTAssertEqual(region.box.centerX + region.box.width / 2, 0.5, accuracy: 1e-8)
        XCTAssertEqual(region.box.centerY - region.box.height / 2, -0.5, accuracy: 1e-8)
        region.change(\.width, to: 2)
        region.change(\.height, to: 0)
        XCTAssertEqual(region.box.width, 1)
        XCTAssertEqual(region.box.height, 0.04)
        XCTAssertEqual(region.box.centerX, 0)
        region.change(\.centerY, to: -1)
        XCTAssertEqual(region.box.centerY, -0.48)
    }
}
