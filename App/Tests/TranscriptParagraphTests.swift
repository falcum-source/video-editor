import EditorCore
import XCTest
@testable import Editor

final class TranscriptParagraphTests: XCTestCase {
    private func document(_ labels: [Int?]) -> TranscriptDocument {
        let id = UUID()
        let words = labels.enumerated().map { index, label in
            TranscriptWord(text: "café🎙️", start: Time(seconds: Double(index)), duration: Time(seconds: 1), speaker: label)
        }
        let file = Transcript(mediaID: id, locale: "en-US", words: words, speakers: ["Ana", "Bo"])
        return TranscriptDocument(timeline: [], source: id, files: [id: file], rate: .ntsc30)
    }

    func testTimecodeNameAndSingleWordTaps() {
        let doc = document([0, 0, 1, 1, nil])
        XCTAssertEqual(doc.tapSelection(at: 0), 0...1)
        XCTAssertEqual(doc.tapSelection(at: (doc.text as NSString).range(of: "Bo").location), 2...3)
        XCTAssertEqual(doc.tapSelection(at: doc.ranges[3].location + 4), 3...3)
        XCTAssertEqual(doc.tapSelection(at: doc.headers[2].location + 2), 4...4)
        XCTAssertNil(doc.tapSelection(at: NSMaxRange(doc.ranges[0])))
        XCTAssertNil(doc.tapSelection(at: doc.headers[1].location))
        XCTAssertNil(doc.tapSelection(at: NSNotFound))
        XCTAssertNil(document([]).tapSelection(at: 0))
    }

    func testExpandingNeverShrinksASelectionOrCrossesAHeading() {
        let doc = document(Array(repeating: 0, count: 48) + [1])
        XCTAssertEqual(doc.paragraph(containing: 23...32), 0...44)
        XCTAssertEqual(doc.paragraph(containing: 46...46), 45...47)
        XCTAssertNil(doc.paragraph(containing: 44...45))
        XCTAssertNil(doc.paragraph(containing: 46...48))
        XCTAssertNil(doc.paragraph(containing: 49...49))
    }
}
