import XCTest
@testable import Editor

final class TransportLayoutTests: XCTestCase {
    func testPhoneFrameStepsKeepClockMarksAndHistoryVisible() throws {
        let cases: [(Bool, Bool, CGFloat)] = [
            (false, false, 375), (false, true, 419), (true, false, 463), (true, true, 507)
        ]
        for (markers, multicam, first) in cases {
            func clock(_ width: CGFloat) -> CGFloat? {
                TransportLayout(width: width, markers: markers, multicam: multicam).phoneStepClockWidth
            }
            for width in [280, 320, first - 0.5] { XCTAssertNil(clock(width)) }
            let controls = 7 + (markers ? 2 : 0) + (multicam ? 1 : 0)
            for width in [first, first + 0.5, first + 15, first + 90] {
                let display = try XCTUnwrap(clock(width))
                XCTAssertGreaterThanOrEqual(display, 63)
                XCTAssertLessThanOrEqual(4 + display + CGFloat(controls) * 44, width)
            }
        }
    }

    func testLandscapePhoneFitsHistoryWithoutClippingMarks() throws {
        for markers in [false, true] {
            for multicam in [false, true] {
                let extras: CGFloat = (markers ? 88 : 0) + (multicam ? 44 : 0)
                let first = 280 + extras
                func layout(_ width: CGFloat) -> TransportLayout {
                    TransportLayout(width: width, markers: markers, multicam: multicam)
                }
                XCTAssertFalse(layout(first - 0.5).pinPairs)
                XCTAssertNil(layout(first - 0.5).compactClockWidth)
                for width in stride(from: first, to: first + 32, by: 0.5) {
                    let row = layout(width)
                    XCTAssertTrue(row.pinPairs)
                    let clock = try XCTUnwrap(row.compactClockWidth)
                    XCTAssertGreaterThanOrEqual(clock, 60)
                    XCTAssertEqual(5 * 44 + extras + clock, width)
                    XCTAssertNil(row.phoneStepClockWidth)
                }
                XCTAssertNil(layout(first + 32).compactClockWidth)
            }
        }
    }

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
                    XCTAssertEqual(layout.navigation == .edits, side >= max(clockAndMarks, historyAndMarkers) + 16)
                }
            }
        }
    }

    func testStudioWideKeepsFrameStepsUntilExtraControlsNeedTheirSpace() {
        let layout = TransportLayout(width: 545, markers: false, multicam: false)
        XCTAssertEqual(layout.navigation, .frames)
        XCTAssertTrue(layout.navigation.showsSteps)
        XCTAssertFalse(layout.fitsInlineClock)
        for markers in [false, true] {
            for multicam in [false, true] where markers || multicam {
                let extra = TransportLayout(width: 545, markers: markers, multicam: multicam)
                XCTAssertEqual(extra.navigation, .bounds)
                XCTAssertFalse(extra.navigation.showsSteps)
            }
        }
    }

    func testIntermediateBreakpointsRespectEverySideButtonAtHalfPointWidths() {
        for markers in [false, true] {
            for multicam in [false, true] {
                let minimum: CGFloat = multicam ? 524 : (markers ? 516 : 436)
                for width in stride(from: CGFloat(390), through: 920, by: 0.5) {
                    let layout = TransportLayout(width: width, markers: markers, multicam: multicam)
                    let count = layout.navigation.rawValue
                    let expected = width < minimum ? 0 : (width < minimum + 88 ? 3 : (width < minimum + 176 ? 5 : 7))
                    XCTAssertEqual(count, expected)
                    XCTAssertEqual(layout.navigation.showsSteps, count >= 5)
                    guard count > 0 else { continue }
                    let edge = (width - CGFloat(count) * 44) / 2
                    let clock: CGFloat = layout.fitsInlineClock ? 200 : 92
                    XCTAssertGreaterThanOrEqual(edge, clock + (multicam ? 88 : 44) + 16)
                    XCTAssertGreaterThanOrEqual(edge, (markers ? 176 : 88) + 16)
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
                    XCTAssertEqual(layout.navigation, .edits)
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
