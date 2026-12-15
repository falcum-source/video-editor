import Foundation
import XCTest
@testable import Editor

final class SpeakerSourceTests: XCTestCase {
    func testAcousticFallbackCannotTransferGuestCorrectionAcrossRecordings() {
        let a = UUID(), b = UUID()
        for mic in [false, true] {
            func guest(_ id: UUID) -> SpeakerReading {
                SpeakerReading(pitch: 3, brightness: -10, level: -20,
                               microphone: mic ? SpeakerMicrophone(mediaID: id, stream: 0) : nil,
                               sourceID: mic ? nil : id)
            }
            let words: [(SpeakerReading, Int?)] = [
                (guest(a), 4), (guest(a), nil), (guest(a), nil),
                (guest(b), nil), (guest(b), nil), (guest(b), nil)
            ]
            XCTAssertEqual(SpeakerReading.labels(words, reserved: [0]), [4, 4, 4, 1, 1, 1])
            // Two observations per recording cannot become a stable voice together.
            let sparse = [words[0], words[1], words[3], words[4]]
            XCTAssertEqual(SpeakerReading.labels(sparse, reserved: []), [4, nil, nil, nil])
        }
    }

    func testInterleavedSourcesKeepGlobalOrderAndRespectLaterCorrections() {
        let a = UUID(), b = UUID()
        let low = SpeakerReading(pitch: 2, brightness: -12, level: -20, sourceID: a)
        let high = SpeakerReading(pitch: 12, brightness: -12, level: -20, sourceID: a)
        let guest = SpeakerReading(pitch: 2, brightness: -12, level: -20, sourceID: b)
        var words = Array(repeating: [low, guest, high], count: 4).flatMap { $0 }.map { ($0, nil as Int?) }
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [1]), [0,2,3, 0,2,3, 0,2,3, 0,2,3])
        words[10].1 = 0
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [1]), [2,0,3, 2,0,3, 2,0,3, 2,0,3])
        XCTAssertEqual(SpeakerReading.labels(words, reserved: Set(1..<63)), [63,0,nil, 63,0,nil, 63,0,nil, 63,0,nil])
    }

    func testSharedManualNumberNeverPropagates() {
        let first = SpeakerReading(pitch: 3, brightness: -10, level: -20, sourceID: UUID())
        let second = SpeakerReading(pitch: 3, brightness: -10, level: -20, sourceID: UUID())
        let words: [(SpeakerReading, Int?)] = [(first, 7), (second, 7), (first, nil), (second, nil), (first, nil), (second, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), words.map { $0.1 })
    }
}
