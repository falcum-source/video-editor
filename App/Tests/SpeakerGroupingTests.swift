import XCTest
@testable import Editor

final class SpeakerGroupingTests: XCTestCase {
    private func tone(_ hz: Double) -> [Float] {
        (0..<12000).map { i in
            let angle = Double(i) * hz * 2 * Double.pi / 48000
            return Float(0.2 * sin(angle) + 0.1 * sin(2 * angle))
        }
    }

    private func sample(_ hz: Double) throws -> SpeakerReading {
        try XCTUnwrap(SpeakerReading.measure(tone(hz)[...]))
    }

    func testParallelPitchSearchMatchesScalarPeaksAndRejections() {
        // Reference one lag at a time, including the end cases where a
        // candidate has no previous peak or still needs its right neighbour.
        func scalar(_ x: [Double]) -> (Int, Double)? {
            var last = 0.0, previous = 0.0
            for lag in 22...110 {
                var cross = 0.0, norm = 0.0
                for i in 0..<208 {
                    let a = x[i], b = x[i + lag]
                    cross += a * b
                    norm += a * a + b * b
                }
                let match = 2 * cross / max(1e-12, norm)
                if last > 0.78, last > previous, last >= match { return (lag - 1, last) }
                previous = last
                last = match
            }
            return nil
        }
        var seed: UInt64 = 112358
        for period in 20...112 {
            for noise in [0.0, 0.6, 1.5] {
                let frame: [Double] = (0..<320).map { i in
                    seed = seed &* 6364136223846793005 &+ 1
                    let angle = 2 * Double.pi * Double(i) / Double(period)
                    return sin(angle) + 0.4 * sin(angle * 2) + noise * (Double(seed >> 32) / 2147483648 - 1)
                }
                let peak = SpeakerReading.pitchPeak(frame), expected = scalar(frame)
                XCTAssertEqual(peak?.lag, expected?.0, "Period \(period), noise \(noise)")
                XCTAssertEqual(peak?.strength ?? 0, expected?.1 ?? 0, accuracy: 1e-12)
            }
        }
        XCTAssertNil(SpeakerReading.pitchPeak(Array(repeating: 0, count: 320)))
        XCTAssertNil(SpeakerReading.pitchPeak(Array(repeating: 1, count: 319)))
    }

    func testQuietLeadInKeepsShortClearVowel() throws {
        let word = [Float](repeating: 0, count: 14400) + tone(120).prefix(7200)
        let measured = try XCTUnwrap(SpeakerReading.measure(word[...]))
        XCTAssertEqual(measured.pitch, try sample(120).pitch, accuracy: 0.1)
    }

    func testLoudInterferenceOutweighsClearFrames() {
        let voice = tone(120)
        let overlap = zip(voice, tone(180)).prefix(7200).map(+)
        XCTAssertNil(SpeakerReading.measure(overlap[...]))
        XCTAssertNil(SpeakerReading.measure((overlap + voice)[...]))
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

    func testSameCorrectionOnDistinctVoicesDoesNotSpread() throws {
        let a = try sample(120), b = try sample(212)
        let labels = SpeakerReading.labels([(a, 4), (a, nil), (a, nil), (b, nil), (b, 4), (b, nil)], reserved: [])
        XCTAssertEqual(labels, [4, nil, nil, nil, 4, nil])
    }

    func testIsolatedCorrectionOutsideTheVoiceDoesNotSpread() throws {
        let a = try sample(120), b = try sample(212)
        let bright = SpeakerReading(pitch: a.pitch, brightness: a.brightness + 12, level: a.level)
        XCTAssertEqual(SpeakerReading.labels([(a, 4), (a, nil), (a, nil), (b, 4)], reserved: []),
                       [4, nil, nil, 4])
        XCTAssertEqual(SpeakerReading.labels([(a, nil), (a, nil), (bright, 4), (a, nil)], reserved: []),
                       [nil, nil, 4, nil])
    }

    private func labels(_ pitches: [Double]) -> [Int?] {
        let readings = pitches.map { SpeakerReading(pitch: $0, brightness: -10, level: -20) }
        return SpeakerReading.labels(readings.map { ($0, nil) }, reserved: [])
    }

    func testIntonationDoesNotEraseReturningVoices() {
        // Three raised syllables used to form a competing group and silence all the low words.
        let phrase: [Double] = [1, 1, 4, 1, 1, 10, 10]
        let expected: [Int?] = [0, 0, nil, 0, 0, 1, 1]
        XCTAssertEqual(labels(phrase + phrase + phrase), expected + expected + expected)
    }

    func testGradualPitchChangesAndNearbyVoicesStayAmbiguous() {
        let sweep: [Double] = [1, 1, 1, 1, 3, 5, 7, 9, 9, 9, 9]
        XCTAssertTrue(labels(sweep).allSatisfy { $0 == nil })
        XCTAssertTrue(labels([2, 5, 2, 5, 2, 5]).allSatisfy { $0 == nil })
    }

    func testBriefReplyCanStillBeRecognisedInALongMonologue() {
        let monologue = Array(repeating: 1.0, count: 50)
        let result = labels(monologue + [9, 9, 9] + monologue)
        XCTAssertEqual(result.compactMap { $0 }.filter { $0 == 0 }.count, 100)
        XCTAssertEqual(Array(result[50...52]), [1, 1, 1])
    }

    func testLastNumberCanBeAllocatedAndReusedWithoutWrapping() throws {
        let a = try sample(120), b = try sample(212)
        let reserved = Set(0..<63)
        let voices = [a, b, a, b, a, b]
        XCTAssertEqual(SpeakerReading.labels([(a, nil), (b, nil), (a, nil), (b, 63), (a, nil), (b, nil)],
                                             reserved: [0, 2]), [1, 63, 1, 63, 1, 63])
        XCTAssertEqual(SpeakerReading.labels(voices.map { ($0, nil) }, reserved: reserved),
                       [63, nil, 63, nil, 63, nil])
        XCTAssertEqual(SpeakerReading.labels([(a, nil), (a, 63), (a, nil)], reserved: reserved), [63, 63, 63])
        XCTAssertEqual(SpeakerReading.labels([(a, nil), (a, 63), (a, nil)], reserved: Set(0..<64)), [nil, 63, nil])
    }

    func testThreeReturningVoicesKeepFirstAppearanceOrder() throws {
        let a = try sample(212), b = try sample(105), c = try sample(150)
        // The first voice is the highest and speaks the least.
        let voices = [a, b, c, b, c, a, b, c, b, c, b, a]
        let labels = SpeakerReading.labels(voices.map { ($0, nil) }, reserved: [])
        XCTAssertEqual(labels, [0, 1, 2, 1, 2, 0, 1, 2, 1, 2, 1, 0])
        XCTAssertEqual(SpeakerReading.labels(Array(zip(voices, labels)), reserved: []), labels)
    }
}
