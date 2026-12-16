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

    func testBriefReplyOnAnotherMicCannotBorrowACorrection() {
        let file = UUID()
        let host = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: file, stream: 2))
        let guest = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: file, stream: 6))
        let words: [(SpeakerReading, Int?)] = [(host, 7), (host, nil), (guest, nil), (host, nil), (guest, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [7, 7, nil, 7, nil])
        // A correction to the less frequent voice cannot spread back either.
        let other: [(SpeakerReading, Int?)] = [(guest, 7), (host, nil), (guest, nil), (host, nil), (host, nil)]
        XCTAssertEqual(SpeakerReading.labels(other, reserved: []), [7, nil, 7, nil, nil])
        // If the editor confirmed both channels, the shared number is intentional.
        var shared = words
        shared[2].1 = 7
        XCTAssertEqual(SpeakerReading.labels(shared, reserved: []), [7, 7, 7, 7, 7])
        // Once both mics have three examples they can stand on their own.
        XCTAssertEqual(SpeakerReading.labels(words + [(guest, nil)], reserved: []), [7, 7, 0, 7, 0, 0])
        // Two independent mics with no corrections retain the existing fallback.
        XCTAssertEqual(SpeakerReading.labels(words.map { ($0.0, nil) }, reserved: []), [0, 0, 0, 0, 0])
    }

    func testSecondCorrectionDoesNotReopenABriefReplyToTheOtherMic() {
        let id = UUID()
        for (host, guest) in [(0, 3), (3, 0)] {
            let a = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: id, stream: host))
            let b = SpeakerReading(pitch: 10, brightness: -10, level: -20, microphone: .init(mediaID: id, stream: guest))
            var reply = a
            reply.microphone = b.microphone
            let words: [(SpeakerReading, Int?)] = [(a, 7), (a, nil), (a, nil), (b, 8), (reply, nil)]
            XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [7, 7, 7, 8, nil])
            // The same rule applies when the long turn follows the interruption.
            XCTAssertEqual(SpeakerReading.labels(Array(words.reversed()), reserved: []), [nil, 8, 7, 7, 7])
            // The editor can explicitly confirm a mic change. Both names survive.
            var switched = words
            switched[4].1 = 7
            XCTAssertEqual(SpeakerReading.labels(switched, reserved: []), [7, 7, 7, 8, 7])
            // A sustained turn from the second mic still uses the confirmed ID.
            XCTAssertEqual(SpeakerReading.labels(words + [(b, nil)], reserved: []),
                           [7, 7, 7, 8, 8, 8])
        }
    }

    func testQuietInputCannotReenableCrossMicrophoneGuess() {
        let file = UUID()
        let host = SpeakerReading(pitch: 3, brightness: -10, level: -20, microphone: .init(mediaID: file, stream: 0))
        var guest = host
        guest.microphone = .init(mediaID: file, stream: 1)
        var quiet = guest
        quiet.requiresIndependentMic = true
        let words: [(SpeakerReading, Int?)] = [(host, 4), (host, nil), (quiet, nil), (guest, nil), (host, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [4, 4, nil, nil, 4])
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [], inferred: [0]), [4, nil, nil, nil, nil])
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

    func testLoneCorrectionAtEitherEndDoesNotCrossAChangeOnABroadPitchMatch() {
        let anchor = SpeakerReading(pitch: 4, brightness: -10, level: -20)
        let edge = SpeakerReading(pitch: 5.5, brightness: -10, level: -20)
        let close = SpeakerReading(pitch: 5.4, brightness: -10, level: -20)
        let turn = SpeakerReading(pitch: 12, brightness: -10, level: -20)
        var words: [(SpeakerReading, Int?)] = [
            (edge, nil), (anchor, 2), (edge, nil), (turn, 8), (edge, nil), (close, nil)
        ]
        let expected: [Int?] = [2, 2, 2, 8, nil, 2]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), expected)
        XCTAssertEqual(SpeakerReading.labels(Array(words.reversed()), reserved: []), Array(expected.reversed()))
        // Supporting that speaker a second time permits broader intonation.
        words[0].1 = 2
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [2, 2, 2, 8, 2, 2])
        words[0].1 = nil
        // A previous automatic label survives a rescan without extending it.
        words[4].1 = 2
        let rescanned = SpeakerReading.labels(words, reserved: [], inferred: [4])
        XCTAssertEqual(rescanned[4], 2)
        XCTAssertEqual(rescanned[3], 8)
        XCTAssertEqual(rescanned[1], 2)
    }

    func testNoSpeakerChangeOrSeparateMicEvidenceKeepsTheBroadMatch() {
        let anchor = SpeakerReading(pitch: 4, brightness: -10, level: -20)
        let edge = SpeakerReading(pitch: 5.5, brightness: -10, level: -20)
        let turn = SpeakerReading(pitch: 12, brightness: -10, level: -20)
        var words: [(SpeakerReading, Int?)] = [
            (edge, nil), (anchor, 2), (edge, nil), (turn, nil), (edge, nil), (edge, nil)
        ]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [2, 2, 2, nil, 2, 2])
        words[3].1 = 8
        let mic = SpeakerMicrophone(mediaID: UUID(), stream: 0)
        for index in words.indices { words[index].0.microphone = mic }
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [2, 2, 2, 8, 2, 2])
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
