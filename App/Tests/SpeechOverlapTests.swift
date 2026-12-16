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

    func testBriefGameClickCannotHideTwoVoicesElsewhereInTheWord() {
        for (low, high) in [(120, 212), (125, 165), (180, 216)] {
            let a = tone(Double(low)), b = tone(Double(high))
            var mixed = zip(a, b).map { 0.22 * ($0 + 0.25 * $1) }
            XCTAssertTrue(SpeechOverlap.likely(mixed[...]))
            mixed[4086] = 0.97
            let padded = [Float](repeating: 0, count: 17) + mixed
            XCTAssertTrue(SpeechOverlap.likely(padded[17...]))
            XCTAssertNil(SpeakerReading.measure(padded[17...]))
        }
    }

    func testTwoBlockClickAndQuantizationDoNotEraseCleanSpeech() {
        let a = tone(120, drift: 2), b = tone(165, drift: -3)
        var clean = a.map { ($0 * 0.22 * 1024).rounded() / 1024 }
        var reply = clean
        for i in 4800..<reply.count { reply[i] += 0.068 * b[i] }
        // Cross a 1 ms boundary, away from the second voice.
        for i in 0..<36 {
            let click = Float(0.91 * sin(Double(i) * 1.21))
            clean[2000 + i] = click
            reply[2000 + i] = click
        }
        XCTAssertFalse(SpeechOverlap.likely(clean[...]))
        XCTAssertNotNil(SpeakerReading.measure(clean[...]))
        XCTAssertTrue(SpeechOverlap.likely(reply[...]))
        XCTAssertNil(SpeakerReading.measure(reply[...]))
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
