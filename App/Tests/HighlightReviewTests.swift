import EditorCore
import XCTest
@testable import Editor

final class HighlightReviewTests: XCTestCase {
    func testScanIsScopedToChosenRegion() {
        let data = HighlightSignals(mediaID: UUID(), duration: Time(seconds: 4),
            video: HighlightVideoFeatures(motion: [0, 0, 0, 1], region: [0, 0, 1, 0]), region: .topLeftFeed)
        var options = HighlightOptions()
        XCTAssertNil(options.score(data, words: []).parts[.region])
        options.region = .topRightFeed
        XCTAssertNil(options.score(data, words: []).parts[.region])
        options.region = .topLeftFeed
        XCTAssertNotNil(options.score(data, words: []).parts[.region])
    }

    func testCustomPhrasesAndBoundedPlot() {
        let data = HighlightSignals(mediaID: UUID(), duration: Time(seconds: 4000))
        var options = HighlightOptions()
        options.setPhrases("  breaking news,, sunrise ")
        let words = [TranscriptWord(text: "Sunrise", start: Time(seconds: 55), duration: Time(seconds: 1))]
        XCTAssertEqual(options.score(data, words: words).keywordHits.count, 1)
        let view = HighlightReview(signals: data, words: words, options: options,
            range: TimeRange(start: Time(seconds: 20), end: Time(seconds: 3900)), rate: .fps30)
        XCTAssertEqual(view.bars.count, 128)
        XCTAssertGreaterThan(view.bars.max() ?? 0, 0)
        options.setPhrases("")
        XCTAssertEqual(options.keywords, .standard)
    }

    func testJumpMapsTrimmedFastClipToTimeline() {
        let clip = Clip(mediaID: UUID(), start: Time(seconds: 5), duration: Time(seconds: 4),
                        sourceStart: Time(seconds: 10), speed: 2)
        let pick = Highlight(range: clip.sourceRange, peak: Time(seconds: 14), score: 1)
        XCTAssertEqual(HighlightReview.jump(pick, clip: clip, rate: .fps30), Time(seconds: 7))
    }
}
