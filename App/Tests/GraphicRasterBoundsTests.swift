import EditorCore
import Foundation
import XCTest
@testable import Editor

final class GraphicRasterBoundsTests: XCTestCase {
    func testThinFullWidthStripDoesNotAllocateAFramePerTick() {
        let frame = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        let bar = GraphicShape(kind: .rectangle, y: 0.494, width: 1, height: 0.012, revealFollowsClip: true)
        for progress in [0.001, 0.25, 0.5, 0.999, 1] {
            let state = bar.state(at: .zero, clipProgress: progress, frameWidth: 3840, frameHeight: 2160)
            let rect = GraphicRasterBounds.rect(bar, state, frameHeight: frame.height).intersection(frame).integral
            XCTAssertEqual(rect.width, frame.width)
            XCTAssertEqual(rect.maxY, frame.maxY)
            XCTAssertGreaterThanOrEqual(rect.height, 28)
            XCTAssertLessThanOrEqual(rect.height, 30)
        }
    }

    func testRotatedCornersCapsAndBarbsHaveRoomForInkAndShadow() {
        let shadow = GraphicShadow(radius: 0.025, offsetX: -0.03, offsetY: 0.02)
        for kind in ShapeKind.allCases {
            for rotation in [-355.0, -90, -40, 0, 37.5, 90, 179, 270] {
                let shape = GraphicShape(kind: kind, x: 0.127, y: -0.134, width: 0.72, height: 0.08,
                                         rotation: rotation, stroke: .white, strokeWidth: 0.02, shadow: shadow,
                                         arrowHead: 0.5, reveal: 0.4)
                let state = shape.state(at: .zero, clipProgress: 0.5, frameWidth: 640, frameHeight: 360)
                let bounds = GraphicRasterBounds.rect(shape, state, frameHeight: 360)
                let dx = state.width / 2, dy = state.height / 2
                var points = shape.outline(width: state.width, height: state.height).map { ($0.x, $0.y) }
                if points.isEmpty { points = [(-dx, -dy), (dx, -dy), (dx, dy), (-dx, dy)] }
                let a = rotation * .pi / 180
                let pad = 2 + state.strokeWidth / 2 + shadow.radius * 3 * 360
                for (x, y) in points {
                    let cx = state.centerX + x * cos(a) - y * sin(a) + shadow.offsetX * 360
                    let cy = state.centerY + x * sin(a) + y * cos(a) + shadow.offsetY * 360
                    XCTAssertTrue(bounds.minX <= cx - pad && bounds.minY <= cy - pad &&
                                  bounds.maxX >= cx + pad && bounds.maxY >= cy + pad,
                                  "\(kind) at \(rotation)°")
                }
            }
        }
    }
}
