import XCTest
@testable import Editor

final class PictureClockTests: XCTestCase {
    func testFractionalCutsAndVariableTimestampsShareAnExactClock() {
        XCTAssertEqual(PictureClock.combining(90_000, with: 60_000), 180_000)
        XCTAssertEqual(PictureClock.combining(24, with: 60), 120)
        XCTAssertEqual(PictureClock.combining(90_000, with: 30_000), 90_000)
        XCTAssertEqual(PictureClock.combining(.max, with: 60_000), .max)
        for scale: Int32 in [600, 1_000, 48_000, 60_000, 90_000] {
            for grid: Int32 in [24, 25, 30, 50, 60, 120, 24_000, 30_000, 60_000, 120_000] {
                let clock = PictureClock.combining(scale, with: grid)
                XCTAssertGreaterThan(clock, 0)
                XCTAssertEqual(clock % scale, 0)
                XCTAssertEqual(clock % grid, 0)
            }
        }
    }
}
