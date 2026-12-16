import EditorCore
import UIKit
import XCTest
@testable import Editor

final class MarkerRibbonTests: XCTestCase {
    @MainActor
    func testGroupedActionsStayDeferredAcrossScrollAndAreReleasedOffscreen() throws {
        let ribbon = MarkerRibbon(frame: CGRect(x: 0, y: 0, width: 480, height: 44))
        var scale = TimelineScale(rate: .fps60, duration: Time(seconds: 30))
        let first = Marker(time: Time(seconds: 1.5), name: "First")
        let second = Marker(time: Time(seconds: 1.6), name: "Second")
        let marks = [first, second]
        ribbon.update(marks, scale: scale, left: 0)
        let button = try XCTUnwrap(ribbon.subviews.compactMap { $0 as? UIButton }.first)
        XCTAssertEqual(button.accessibilityLabel, "2 markers")
        XCTAssertTrue(button.showsMenuAsPrimaryAction)
        let menu = try XCTUnwrap(button.menu)
        XCTAssertTrue(menu.children.first is UIDeferredMenuElement)
        let start = button.frame
        ribbon.update(marks, scale: scale, left: 12)
        XCTAssertTrue(button.menu?.children.first is UIDeferredMenuElement)
        XCTAssertEqual(button.frame.minX, start.minX - 12, accuracy: 0.001)

        ribbon.update(marks, scale: scale, left: 110)
        XCTAssertNil(button.menu)
        XCTAssertFalse(button.showsMenuAsPrimaryAction)
        XCTAssertEqual(button.accessibilityIdentifier, "timeline.marker.\(second.id)")
        XCTAssertTrue(button.accessibilityLabel?.contains(scale.rate.timecode(second.time)) == true)
        scale.rate = .fps24
        ribbon.update(marks, scale: scale, left: 110)
        XCTAssertTrue(button.accessibilityLabel?.contains(scale.rate.timecode(second.time)) == true)
        ribbon.update(marks, scale: scale, left: 0)
        XCTAssertNotNil(button.menu)
        ribbon.update([], scale: scale, left: 0)
        XCTAssertTrue(button.isHidden)
        XCTAssertNil(button.menu)
    }
}
