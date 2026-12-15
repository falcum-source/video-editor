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
