import XCTest
@testable import Editor

final class TransportLayoutTests: XCTestCase {
    func testCompactTransportKeepsEachFixedButtonAndOneScrollingTarget() {
        for width: CGFloat in [141.6, 176, 220, 267, 268, 280, 320, 356, 375, 390, 400, 430] {
            for markers in [true, false] {
                for multicam in [true, false] {
                    let layout = TransportLayout(width: width, markers: markers, multicam: multicam)
                    let centre = width - (layout.pinPairs ? 176 : 88)
                    XCTAssertGreaterThanOrEqual(centre, 44)
                    if width >= 280 {
                        let extra: CGFloat = (markers ? 88 : 0) + (multicam ? 44 : 0)
                        XCTAssertGreaterThanOrEqual(centre, (layout.pinPairs ? 0 : 44) + extra)
                    }
                }
            }
        }
    }

    func testClockAndHistoryOnMarkerTimelines() {
        XCTAssertTrue(TransportLayout(width: 320, markers: false, multicam: false).pinPairs)
        XCTAssertFalse(TransportLayout(width: 320, markers: true, multicam: false).pinPairs)
        XCTAssertTrue(TransportLayout(width: 390, markers: true, multicam: false).pinPairs)
        XCTAssertFalse(TransportLayout(width: 375, markers: true, multicam: true).pinPairs)
        XCTAssertTrue(TransportLayout(width: 430, markers: true, multicam: true).pinPairs)
    }
}
