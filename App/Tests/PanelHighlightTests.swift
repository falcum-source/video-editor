import Foundation
import XCTest
@testable import Editor

final class PanelHighlightTests: XCTestCase {
    func testGuideChangesOnlyAtDestinationBoundaries() throws {
        for width: CGFloat in [720, 1024, 1280] {
            let layout = PanelLayout(size: CGSize(width: width, height: width * 0.65), rowFraction: 0.54,
                                     sideFraction: 0.24, timelineFirst: false)
            for preset in [WorkspacePreset.studio, .wide] {
                let panels = try XCTUnwrap(preset.layout.panels)
                let map = layout.dropMap(.effects, in: panels, standardWidth: nil)
                var last: PanelLayout.Highlight?
                var updates = 1
                for i in 0...239 {
                    let point = CGPoint(x: width * CGFloat(i) / 240, y: 105)
                    let next = map.highlight(at: point)
                    if next != last {
                        updates += 1
                        last = next
                    }
                    let landing = map.landing(at: point)
                    XCTAssertEqual(last?.frame, landing?.frame)
                    XCTAssertEqual(last?.divider, landing?.divider)
                    XCTAssertEqual(last?.label, landing?.label)
                }
                XCTAssertGreaterThan(updates, 1)
                XCTAssertLessThan(updates, 20)
            }
        }
    }

    func testFloatAndBlockedRegionsEndTheOldGuide() throws {
        let layout = PanelLayout(size: CGSize(width: 1280, height: 916), rowFraction: 0.58,
                                 sideFraction: 0.25, timelineFirst: false)
        var panels = PanelArrangement()
        panels.float(.controls)
        let map = layout.dropMap(.effects, in: panels, standardWidth: nil)
        let target = layout.floatTarget
        let point = CGPoint(x: target.midX, y: target.midY)
        let plan = try XCTUnwrap(map.highlight(at: point))
        XCTAssertEqual(plan.label, "Float Effects")
        XCTAssertEqual(map.highlight(at: CGPoint(x: point.x + 40, y: point.y + 3)), plan)
        XCTAssertNil(map.highlight(at: CGPoint(x: -1, y: 12)))
        let window = panels.frame(for: .controls, in: layout.size)
        XCTAssertNil(map.highlight(at: CGPoint(x: window.midX, y: window.midY)))
    }
}
