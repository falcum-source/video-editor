import EditorCore
import Foundation
import XCTest
@testable import Editor

final class TitlePreviewTests: XCTestCase {
    private let size = CGSize(width: 1920, height: 1080)

    func testMinuteOfStaticOverlaysAndChangingCaptionsReusesOnlyIdenticalDrawings() throws {
        // Three persistent overlays, one new caption every three seconds.
        let overlays = ["Fast Replay • 60 fps", "LIVE", "Avery Lee | Post Production"].map { TitleContent(text: $0) }
        let captions = (1...20).map { TitleContent(text: "Take \($0) we captured this last night at the old theater") }
        var drawings: [TitlePreviewKey: TitleFrameState] = [:]
        for frame in 0..<3600 {
            let time = Time(seconds: Double(frame % 180) / 60)
            for title in overlays + [captions[frame / 180]] {
                let key = try XCTUnwrap(TitlePreviewKey(title, size: size))
                let expected = title.layout(at: time, clipDuration: Time(seconds: 3)).forDrawing(title)
                if let old = drawings[key] {
                    XCTAssertEqual(old, expected)
                } else {
                    drawings[key] = expected
                }
            }
        }
        XCTAssertEqual(drawings.count, 23)
    }

    func testVisualChangesInvalidateEvenWithIdenticalText() throws {
        let word = TitleWord(text: "Go", start: .zero, duration: Time(seconds: 1))
        var title = TitleContent(text: "Go", emphasisColor: .black, words: [word])
        let key = try XCTUnwrap(TitlePreviewKey(title, size: size))
        XCTAssertNotEqual(key, TitlePreviewKey(title, size: CGSize(width: 1280, height: 720)))
        title.shadow = .black
        XCTAssertNotEqual(key, TitlePreviewKey(title, size: size))
        title.shadow = nil
        title.words[0].emphasis = true
        XCTAssertNotEqual(key, TitlePreviewKey(title, size: size))
        title.highlight = .white
        XCTAssertNil(TitlePreviewKey(title, size: size))
        title.highlight = nil
        title.highlightBackground = .black
        XCTAssertNil(TitlePreviewKey(title, size: size))
        title.highlightBackground = nil
        title.animation.inStyle = .typewriter
        XCTAssertNil(TitlePreviewKey(title, size: size))
    }
}
