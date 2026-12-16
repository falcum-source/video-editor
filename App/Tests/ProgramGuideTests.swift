import XCTest
@testable import Editor

final class ProgramGuideTests: XCTestCase {
    func testSafeAreasFollowTheFittedPictureWithoutPanelPadding() {
        for size in [CGSize(width: 1920, height: 1080), CGSize(width: 113.25, height: 201.5),
                     CGSize(width: 201, height: 201)] {
            for (guide, fraction) in [(ProgramGuide.action, CGFloat(0.9)), (.title, 0.8)] {
                let lines = guide.lines(in: size)
                XCTAssertEqual(lines.count, 1)
                let box = lines[0]
                XCTAssertEqual(box.first, box.last)
                XCTAssertEqual(box[2].x - box[0].x, size.width * fraction, accuracy: 1e-8)
                XCTAssertEqual(box[2].y - box[0].y, size.height * fraction, accuracy: 1e-8)
                XCTAssertEqual(box[0].x + box[2].x, size.width, accuracy: 1e-8)
                XCTAssertEqual(box[0].y + box[2].y, size.height, accuracy: 1e-8)
            }
        }
    }

    func testThirdsAndCentreAreIndependentSegments() {
        let lines = ProgramGuide.thirds.lines(in: CGSize(width: 360, height: 640))
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], [CGPoint(x: 120, y: 0), CGPoint(x: 120, y: 640)])
        XCTAssertEqual(lines[1][0].x, 240)
        XCTAssertEqual(lines[2][0].y, 640.0 / 3, accuracy: 1e-8)
        XCTAssertEqual(lines[3][1].y, 1280.0 / 3, accuracy: 1e-8)
        for side in [1, 32, 800] as [CGFloat] {
            let lines = ProgramGuide.centre.lines(in: CGSize(width: side, height: 600))
            XCTAssertEqual(lines.count, 2)
            for line in lines {
                XCTAssertEqual((line[0].x + line[1].x) / 2, side / 2)
                XCTAssertEqual((line[0].y + line[1].y) / 2, 300)
                XCTAssertTrue(line.allSatisfy { (0...side).contains($0.x) && (0...600).contains($0.y) })
            }
            XCTAssertEqual(lines[0][1].x - lines[0][0].x, lines[1][1].y - lines[1][0].y, accuracy: 1e-8)
        }
    }

    func testTransientWindowSizesDrawNothing() {
        for guide in ProgramGuide.allCases {
            XCTAssertTrue(guide.lines(in: .zero).isEmpty)
            XCTAssertTrue(guide.lines(in: CGSize(width: 120, height: 0)).isEmpty)
            XCTAssertTrue(guide.lines(in: CGSize(width: CGFloat.infinity, height: 200)).isEmpty)
        }
    }
}
