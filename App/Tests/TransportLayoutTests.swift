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

    func testCentredNavigationReservesSpaceForOptionalCommands() {
        for markers in [false, true] {
            for multicam in [false, true] {
                for width in 390...1024 {
                    let layout = TransportLayout(width: CGFloat(width), markers: markers, multicam: multicam)
                    let side = (CGFloat(width) - 7 * 44) / 2
                    let clockAndMarks: CGFloat = multicam ? 180 : 136
                    let historyAndMarkers: CGFloat = markers ? 176 : 88
                    XCTAssertEqual(layout.fitsNavigation, side >= max(clockAndMarks, historyAndMarkers) + 16)
                }
            }
        }
    }

    func testInlineDurationNeverPushesClockOrMarksUnderNavigation() {
        for multicam in [false, true] {
            let firstWidth: CGFloat = multicam ? 916 : 828
            for markers in [false, true] {
                for width in stride(from: CGFloat(140), through: 1366, by: 0.5) {
                    let layout = TransportLayout(width: width, markers: markers, multicam: multicam)
                    XCTAssertEqual(layout.fitsInlineClock, width >= firstWidth)
                    guard layout.fitsInlineClock else { continue }
                    XCTAssertTrue(layout.fitsNavigation)
                    let startEdge = width / 2 - 3.5 * 44
                    let clockEnd: CGFloat = 14 + 108 + 18 + 74
                    XCTAssertLessThanOrEqual(clockEnd + (multicam ? 88 : 44), startEdge)
                    XCTAssertLessThanOrEqual(14 + (markers ? 176 : 88), startEdge)
                }
            }
        }
    }

    func testShortProgramShowsTheClockBeforeOptionalJumpsCoverIt() {
        for width in 280...430 {
            for markers in [true, false] {
                for multicam in [true, false] {
                    let layout = TransportLayout(width: CGFloat(width), markers: markers, multicam: multicam)
                    let screen = CGFloat(width) - (layout.pinPairs ? 176 : 132)
                    let extras: CGFloat = (markers ? 88 : 0) + (multicam ? 44 : 0)
                    let first = layout.clockFirst(largeText: false)
                    XCTAssertGreaterThanOrEqual(screen - (first ? 0 : extras), 92)
                    // Keep marker arrows at the front when they already fit.
                    if screen - extras >= 92 { XCTAssertFalse(first) }
                    XCTAssertEqual(layout.clockFirst(largeText: true), markers || multicam)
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
