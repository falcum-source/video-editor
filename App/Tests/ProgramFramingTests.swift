import XCTest
@testable import Editor

final class ProgramFramingTests: XCTestCase {
    let wide = CGSize(width: 1920, height: 1080)
    let room = CGSize(width: 640, height: 420)

    func testFitAndAllDesktopPercentagesShareOnePlayerSize() {
        for frame in [wide, CGSize(width: 1080, height: 1920), CGSize(width: 7680, height: 4320)] {
            for available in [room, CGSize(width: 271, height: 133), CGSize(width: 200, height: 630)] {
                for d: CGFloat in [1, 2, 3] {
                    let fitted = ProgramFraming(room: available, pixels: frame, displayScale: d, position: .fit)
                    XCTAssertEqual(fitted.scale, 1)
                    XCTAssertEqual(fitted.picture.midX, available.width / 2, accuracy: 1e-7)
                    XCTAssertEqual(fitted.picture.midY, available.height / 2, accuracy: 1e-7)
                    XCTAssertEqual(min(available.width - fitted.fit.width, available.height - fitted.fit.height), 0,
                                   accuracy: 1e-7)
                    for step in ProgramPosition.steps {
                        let inspection = ProgramFraming(room: available, pixels: frame, displayScale: d,
                                                        position: ProgramPosition(zoom: step))
                        XCTAssertEqual(inspection.fit, fitted.fit)
                        XCTAssertEqual(inspection.picture.width * d, frame.width * step, accuracy: 1e-7)
                        XCTAssertEqual(inspection.picture.height * d, frame.height * step, accuracy: 1e-7)
                    }
                }
            }
        }
    }

    func testPinchPreservesThePicturePointUnderMovingFingers() {
        let initial = ProgramFraming(room: room, pixels: wide, displayScale: 2, position: ProgramPosition(zoom: 1))
        let start = CGPoint(x: 260, y: 120)
        let end = CGPoint(x: 340, y: 160)
        let changed = initial.moved(from: start, to: end, magnification: 2)
        let final = ProgramFraming(room: room, pixels: wide, displayScale: 2, position: changed)
        XCTAssertEqual((start.x - initial.picture.minX) / initial.picture.width,
                       (end.x - final.picture.minX) / final.picture.width, accuracy: 1e-8)
        XCTAssertEqual((start.y - initial.picture.minY) / initial.picture.height,
                       (end.y - final.picture.minY) / final.picture.height, accuracy: 1e-8)
        let restored = final.moved(from: end, to: start, magnification: 0.5)
        XCTAssertEqual(restored.focus.x, 0.5, accuracy: 1e-8)
        XCTAssertEqual(restored.focus.y, 0.5, accuracy: 1e-8)
    }

    func testPanReachesBothEdgesWithoutDraggingSmallPicturesOutOfTheRoom() {
        for step in ProgramPosition.steps {
            let frame = ProgramFraming(room: room, pixels: wide, displayScale: 2, position: ProgramPosition(zoom: step))
            for delta: CGFloat in [-10_000, 10_000] {
                let p = frame.moved(from: .zero, to: CGPoint(x: delta, y: delta))
                let moved = ProgramFraming(room: room, pixels: wide, displayScale: 2, position: p)
                let targetX = moved.picture.width < room.width ? (room.width - moved.picture.width) / 2 :
                    delta > 0 ? 0 : room.width - moved.picture.width
                let targetY = moved.picture.height < room.height ? (room.height - moved.picture.height) / 2 :
                    delta > 0 ? 0 : room.height - moved.picture.height
                XCTAssertEqual(moved.picture.minX, targetX, accuracy: 1e-7)
                XCTAssertEqual(moved.picture.minY, targetY, accuracy: 1e-7)
            }
        }
    }

    func testFocusSurvivesResizeAndFitRestoresCentre() {
        let position = ProgramPosition(zoom: 4, focus: CGPoint(x: 0.37, y: 0.6))
        for available in [room, CGSize(width: 217, height: 694), CGSize(width: 900, height: 420)] {
            let frame = ProgramFraming(room: available, pixels: wide, displayScale: 2, position: position)
            XCTAssertEqual((available.width / 2 - frame.picture.minX) / frame.picture.width, 0.37, accuracy: 1e-7)
            XCTAssertEqual((available.height / 2 - frame.picture.minY) / frame.picture.height, 0.6, accuracy: 1e-7)
        }
        let view = ProgramInspection()
        view.set(position)
        view.choose(2)
        XCTAssertEqual(view.position.focus, position.focus)
        view.choose(nil)
        XCTAssertEqual(view.position, .fit)
        XCTAssertEqual(view.position.title, "Fit")
    }

    func testBoundsAndTemporaryWindowSizes() {
        for faulty in [CGSize.zero, CGSize(width: -55, height: 344), CGSize(width: CGFloat.nan, height: 678)] {
            let frame = ProgramFraming(room: faulty, pixels: wide, displayScale: 2, position: .fit)
            XCTAssertEqual(frame.picture, .zero)
            XCTAssertEqual(frame.moved(from: .zero, to: .zero), .fit)
        }
        XCTAssertEqual(ProgramPosition(zoom: 20).title, "800%")
        XCTAssertEqual(ProgramPosition(zoom: 0.001).title, "10%")
        XCTAssertEqual(ProgramPosition(zoom: .infinity), .fit)
        XCTAssertEqual(ProgramPosition(zoom: .nan), .fit)
        XCTAssertEqual(ProgramPosition(zoom: -1), .fit)
    }
}
