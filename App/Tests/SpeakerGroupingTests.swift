import XCTest
@testable import Editor

final class SpeakerGroupingTests: XCTestCase {
    private func sample(_ hz: Double) throws -> SpeakerReading {
        let signal: [Float] = (0..<12000).map { i in
            let angle = Double(i) * hz * 2 * Double.pi / 48000
            return Float(0.2 * sin(angle) + 0.1 * sin(2 * angle))
        }
        return try XCTUnwrap(SpeakerReading.measure(signal[...]))
    }

    func testReturningVoiceAndSeparateMics() throws {
        let a = try sample(120), b = try sample(212)
        let labels = SpeakerReading.labels([a, a, b, b, b, a].map { ($0, nil) }, reserved: [0])
        XCTAssertEqual(labels, [1, 1, 2, 2, 2, 1])
        XCTAssertNil(SpeakerReading.dominant([a, b]))
        XCTAssertNotNil(SpeakerReading.dominant([a]))
        XCTAssertNil(SpeakerReading.measure([Float](repeating: 0, count: 12000)[...]))
    }

    func testAmbiguityAndManualCorrections() throws {
        let a = try sample(128)
        XCTAssertEqual(SpeakerReading.labels([(a, 4), (a, nil), (a, 5)], reserved: []), [4, nil, 5])
        XCTAssertEqual(SpeakerReading.labels([(a, 4), (a, nil), (a, nil)], reserved: [4]), [4, nil, nil])
        XCTAssertEqual(SpeakerReading.labels([(a, nil), (a, nil)], reserved: []), [nil, nil])
    }
}
