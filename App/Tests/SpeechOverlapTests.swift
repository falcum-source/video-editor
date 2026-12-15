import XCTest
@testable import Editor

final class SpeechOverlapTests: XCTestCase {
    private func tone(_ hz: Double, drift: Double = 0, second: Double = 0.5) -> [Float] {
        (0..<12000).map { i in
            let time = Double(i) / 48000
            let phase = (hz + 2 * time * drift) * time * 2 * Double.pi
            return Float(0.18 * (sin(phase) + second * sin(2 * phase) + 0.4 * sin(3 * phase)))
        }
    }

    func testUnequalVoicesInNonzeroBasedSlice() {
        for (low, high) in [(120, 212), (110, 175), (150, 223)] {
            let a = tone(Double(low)), b = tone(Double(high))
            let mixed = zip(a, b).map { $0 + 0.5 * $1 }
            let padded = [Float](repeating: 0, count: 107) + mixed
            XCTAssertTrue(SpeechOverlap.likely(padded[107...]))
            XCTAssertTrue(SpeechOverlap.likely(padded[107..<(107 + 5760)]))
        }
    }

    func testSingleVoiceWithStrongHarmonicsAndPitchBends() {
        for hz in stride(from: 80.0, through: 310.0, by: 10) {
            for drift in [-15.0, 0, 18] {
                XCTAssertFalse(SpeechOverlap.likely(tone(hz, drift: drift, second: 2)[...]))
            }
        }
        let first = tone(120), second = tone(212)
        XCTAssertFalse(SpeechOverlap.likely((first + second)[...]))
        // A second pitch exactly one octave up could be part of the same vowel.
        XCTAssertFalse(SpeechOverlap.likely(zip(first, tone(240)).map { $0 + 0.5 * $1 }[...]))
    }

    func testShortAndSilentInputs() {
        XCTAssertFalse(SpeechOverlap.likely([]))
        XCTAssertFalse(SpeechOverlap.likely(tone(150).prefix(5759)))
        XCTAssertFalse(SpeechOverlap.likely([Float](repeating: 0, count: 12000)[...]))
    }
}
