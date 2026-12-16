import EditorCore
import XCTest
@testable import Editor

final class TimelineAddressTests: XCTestCase {
    func testDisplayedFramesRoundTripAcrossRatesAndLongHours() throws {
        for rate in [FrameRate.fps24, .ntsc24, .fps25, .fps30, .ntsc30, .fps50, .fps60, .ntsc60, FrameRate(120)] {
            let nominal = Int64(rate.framesPerSecond.rounded())
            let address = TimelineAddress(rate: rate, duration: Time(seconds: 400_000), origin: .zero)
            for second: Int64 in [0, 1, 59, 60, 3599, 3600, 360_000] {
                for frame in 0..<nominal {
                    let time = rate.time(ofFrame: second * nominal + frame)
                    let text = rate.timecode(time)
                    XCTAssertEqual(try address.read(text, unit: .timecode).get(), time)
                    XCTAssertEqual(try address.read(text, unit: .seconds).get(), time)
                }
            }
        }
    }

    func testTimecodeDigitsAndExplicitUnits() throws {
        let rate = FrameRate.ntsc30
        let address = TimelineAddress(rate: rate, duration: Time(seconds: 3604), origin: .zero)
        XCTAssertEqual(try address.read("120", unit: .timecode).get(), rate.time(ofFrame: 50))
        XCTAssertEqual(try address.read("120", unit: .frames).get(), rate.time(ofFrame: 120))
        XCTAssertEqual(try address.read("120", unit: .seconds).get(), rate.time(ofFrame: 3596))
        XCTAssertEqual(try address.read(" 01:00:00:00 ", unit: .seconds).get(), rate.time(ofFrame: 108_000))
        XCTAssertEqual(try address.read("1,5", unit: .seconds).get(), rate.time(ofFrame: 45))
        XCTAssertEqual(try address.read("١٫٥", unit: .seconds).get(), rate.time(ofFrame: 45))
        let high = TimelineAddress(rate: FrameRate(120), duration: Time(seconds: 10), origin: .zero)
        XCTAssertEqual(try high.read("1119", unit: .timecode).get(), high.rate.time(ofFrame: 239))
        XCTAssertEqual(try high.read("1000", unit: .timecode).get(), high.rate.time(ofFrame: 120))
    }

    func testExplicitDropFrameSkipsAndTenthMinute() throws {
        for rate in [FrameRate.ntsc30, .ntsc60] {
            let address = TimelineAddress(rate: rate, duration: Time(seconds: 7200), origin: .zero)
            let factor: Int64 = rate == .ntsc30 ? 1 : 2
            for minute: Int64 in 0...60 {
                let prefix = String(format: "%02lld:%02lld:00;", minute / 60, minute % 60)
                let start = (minute * 1_800 - (minute - minute / 10) * 2) * factor
                for frame: Int64 in 0...4 {
                    let result = address.read(prefix + "0\(frame)", unit: .timecode)
                    if minute % 10 != 0 && frame < factor * 2 {
                        XCTAssertEqual(result, .failure(.skipped))
                    } else {
                        XCTAssertEqual(try result.get(), rate.time(ofFrame: start + frame))
                    }
                }
            }
        }
        for rate in [FrameRate.fps30, .fps60, .ntsc24] {
            let address = TimelineAddress(rate: rate, duration: Time(seconds: 30), origin: .zero)
            XCTAssertEqual(address.read("00:00:00;03", unit: .timecode), .failure(.unsupported))
        }
    }

    func testFrameOffsetsUseDisplayedFrameAndRespectBothEnds() throws {
        let rate = FrameRate.fps24
        let address = TimelineAddress(rate: rate, duration: rate.time(ofFrame: 20),
                                      origin: Time(flicks: rate.time(ofFrame: 11).flicks - 1))
        XCTAssertEqual(try address.read("+1", unit: .frames).get(), rate.time(ofFrame: 11))
        XCTAssertEqual(try address.read("-10f", unit: .seconds).get(), .zero)
        XCTAssertEqual(try address.read("−10", unit: .frames).get(), .zero)
        XCTAssertEqual(try address.read("10F", unit: .seconds).get(), rate.time(ofFrame: 10))
        XCTAssertEqual(try address.read("+10f", unit: .seconds).get(), address.duration)
        XCTAssertEqual(address.read("-11", unit: .frames), .failure(.range))
        XCTAssertEqual(address.read("+11", unit: .frames), .failure(.range))
        XCTAssertEqual(address.read("00:00:00:21", unit: .timecode), .failure(.range))
    }

    func testRejectMalformedFieldsAndOverflow() {
        let address = TimelineAddress(rate: .ntsc30, duration: Time(seconds: 24_000), origin: Time(seconds: 6))
        for input in ["", "1:2:3", "00:60:00:00", "00:00:60:00", "00:01:00:30", "00:00:00:123",
                      "00;00:01:01", "00;00:00;01", "::00:20", "-10", "123.4", "0000f", "999999999999999999999"] {
            XCTAssertThrowsError(try address.read(input, unit: .timecode).get(), input)
        }
        for input in ["1e309", "-9", "nan", "infinity", "1.2f", "+9223372036854775807f",
                      "9223372036854775807f", "1e300", "24001", String(repeating: "0", count: 200)] {
            XCTAssertThrowsError(try address.read(input, unit: .seconds).get(), input)
        }
    }
}
