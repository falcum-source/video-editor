import Foundation
import XCTest
@testable import Editor

final class SpeakerEvidenceTests: XCTestCase {
    func testIndependentMicrophonesSeparateEqualPitchWithoutCrossFileReuse() {
        let file = UUID()
        let other = UUID()
        let sequence = [file, other].flatMap { id in
            [0, 1, 0, 1, 0, 1].map { channel in
                SpeakerReading(pitch: 3, brightness: -10, level: -20,
                               microphone: SpeakerMicrophone(mediaID: id, stream: channel))
            }
        }
        XCTAssertEqual(SpeakerReading.labels(sequence.map { ($0, nil) }, reserved: [1]),
                       [0, 2, 0, 2, 0, 2, 3, 4, 3, 4, 3, 4])
    }

    func testConflictingMicrophoneCorrectionsDoNotSpread() {
        let id = UUID()
        let a = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: id, stream: 0))
        let b = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: id, stream: 1))
        let inputs: [(SpeakerReading, Int?)] = [(a, 7), (b, nil), (a, nil), (b, nil), (a, 8), (b, nil)]
        XCTAssertEqual(SpeakerReading.labels(inputs, reserved: []), [7, 0, nil, 0, 8, 0])
        XCTAssertEqual(SpeakerReading.labels([(a, 7), (a, nil), (b, 7), (b, nil), (a, nil), (b, nil)],
                                             reserved: []), [7, nil, 7, nil, nil, nil])
    }

    func testNearbyCorrectionJustOutsidePeakRequiresRepeatedSupport() {
        let a = SpeakerReading(pitch: 2, brightness: -10, level: -20)
        let b = SpeakerReading(pitch: 5, brightness: -10, level: -20)
        let far = SpeakerReading(pitch: 10, brightness: -10, level: -20)
        // The second voice is outside the peak's two-semitone window but
        // still too close to distinguish from a change in intonation.
        var words: [(SpeakerReading, Int?)] = [(a, 4), (a, 4), (b, 7), (a, nil), (a, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [4, 4, 7, nil, nil])
        words[3].1 = 4
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [4, 4, 7, 4, 4])
        words[3].1 = nil
        words[2] = (far, 7)
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [4, 4, 7, 4, 4])
    }

    func testLoneCorrectionBetweenDifferentVoicesNeedsClosePitchBeyondEachChange() {
        let edge = SpeakerReading(pitch: 5.5, brightness: -10, level: -20)
        let anchor = SpeakerReading(pitch: 4, brightness: -10, level: -20)
        let close = SpeakerReading(pitch: 5, brightness: -10, level: -20)
        let low = SpeakerReading(pitch: -2, brightness: -10, level: -20)
        let high = SpeakerReading(pitch: 12, brightness: -10, level: -20)
        var words: [(SpeakerReading, Int?)] = [
            (edge, nil), (close, nil), (low, 1), (edge, nil), (anchor, 2),
            (edge, nil), (high, 3), (close, nil), (edge, nil)
        ]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [nil, 2, 1, 2, 2, 2, 3, 2, nil])
        // A repeated correction supports the broader range.
        words[3].1 = 2
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [2, 2, 1, 2, 2, 2, 3, 2, 2])
        // Two speakers alternating do not meet the three-voice condition.
        words[3].1 = nil
        words[6] = (low, 1)
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [2, 2, 1, 2, 2, 2, 1, 2, 2])
    }

    func testClosePitchNeedsDistinctRepeatedSpectralEvidence() {
        let a = SpeakerReading(pitch: 4, brightness: -13, level: -20)
        let b = SpeakerReading(pitch: 4.5, brightness: -5, level: -20)
        let unclear = SpeakerReading(pitch: 4, brightness: -9, level: -20)
        let values: [(SpeakerReading, Int?)] = [(a, 5), (b, 8), (a, 5), (b, 8), (a, 5), (b, 8),
                                                  (a, nil), (b, nil), (unclear, nil)]
        XCTAssertEqual(SpeakerReading.labels(values, reserved: []), [5, 8, 5, 8, 5, 8, 5, 8, nil])
        XCTAssertEqual(SpeakerReading.labels(values, reserved: [5, 8]), values.map { $0.1 })
    }

    func testIsolatedCompetitorAndLateContradictionCannotConfirmSimilarVoices() {
        let a = SpeakerReading(pitch: 4, brightness: -13, level: -20)
        let b = SpeakerReading(pitch: 4, brightness: -5, level: -20)
        var words: [(SpeakerReading, Int?)] = Array(repeating: (a, 0), count: 25)
        words += [(b, 1), (a, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), words.map { $0.1 })
        words += [(b, 1), (b, 1), (b, 0)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), words.map { $0.1 })
    }
}
