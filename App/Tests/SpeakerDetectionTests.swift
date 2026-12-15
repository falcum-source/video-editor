import EditorCore
import XCTest
@testable import Editor

final class SpeakerDetectionTests: XCTestCase {
    func testBlankAndNumberedPaddingDoNotReserveVoices() {
        let id = UUID()
        var names = Array(repeating: " ", count: 64)
        names[0] = ""
        names[1] = " Speaker 2\n"
        names[63] = " Kai "
        let file = Transcript(mediaID: id, locale: "en", words: [], speakers: names)
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: [id: file], observed: [63]), [63])
    }

    func testReturningVoiceCanReuseOnlyAnObservedUnnamedNumber() {
        let words = [0, 1, 2].map { id in
            TranscriptWord(text: "Hi", start: Time(seconds: Double(id)), duration: Time(seconds: 0.5), speaker: id)
        }
        let file = Transcript(mediaID: UUID(), locale: "en", words: words, speakers: ["Speaker 1", "", ""])
        let other = Transcript(mediaID: UUID(), locale: "en", words: [], speakers: ["", " Sam "])
        let files = [file.mediaID: file, other.mediaID: other]
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: files, observed: [0, 1]), [1, 2])
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: files, observed: []), [0, 1, 2])
    }

    func testEmptyRecognitionLeavesSourceAvailableForRetry() {
        let id = UUID()
        let locale = Locale(identifier: "en-US")
        let blank = TranscribedWord(text: "  \n", start: .zero, duration: Time(seconds: 0.5))
        let word = TranscribedWord(text: "Hello", start: .zero, duration: Time(seconds: 1))
        XCTAssertNil(EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: []))
        XCTAssertNil(EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: [blank]))
        let file = EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: [blank, word])
        XCTAssertEqual(file?.mediaID, id)
        XCTAssertEqual(file?.locale, locale.identifier)
        XCTAssertEqual(file?.words.map(\.text), ["Hello"])
    }
}
