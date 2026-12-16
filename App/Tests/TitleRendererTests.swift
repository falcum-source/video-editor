import AVFoundation
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class TitleRendererTests: XCTestCase {
    private func pixels(_ image: CIImage, in rect: CGRect) throws -> [UInt8] {
        let bounds = rect.integral.intersection(image.extent)
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width > 0, height > 0 else { XCTFail("No pixels in the requested region"); return [] }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            ColorFrames.context.render(image, toBitmap: buffer.baseAddress!, rowBytes: width * 4,
                                       bounds: bounds, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        return bytes
    }

    func testPreviewReusesStaticGraphUntilEvictionAndMatchesFinalPixels() throws {
        let renderer = TitleRenderer()
        let size = CGSize(width: 640, height: 360)
        var calls = 0
        var title = TitleContent(text: "Replay begins", background: .black, shadow: .black)
        func frame(_ seconds: Double, preview: Bool = true) throws -> CIImage {
            try XCTUnwrap(renderer.image(title, size: size, preview: preview) {
                calls += 1
                return title.layout(at: Time(seconds: seconds), clipDuration: Time(seconds: 3))
            })
        }
        let first = try frame(0)
        let last = try frame(2.9)
        XCTAssertEqual(calls, 1)
        let final = try frame(2.9, preview: false)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(try pixels(last, in: last.extent), try pixels(final, in: final.extent))
        renderer.clear()
        _ = try frame(1)
        XCTAssertEqual(calls, 3)
        title.highlight = .black
        _ = try frame(0)
        let highlighted = try frame(1)
        XCTAssertEqual(calls, 5)
        XCTAssertNotEqual(try pixels(first, in: first.extent), try pixels(highlighted, in: highlighted.extent))
    }

    func testWordSpansKeepGraphemesAndLogicalOrderAcrossWrappedLines() {
        let words = ["مَرْحَبًا", "שָׁלוֹם", "cafe\u{301}", "👩🏽‍💻", String(repeating: "また明日", count: 6)]
        let title = TitleContent(text: words.joined(separator: " "), size: 0.045)
        let layout = TitleLayout(title, size: CGSize(width: 720, height: 1280))
        XCTAssertEqual(layout.pieceRanges.count, words.count)
        XCTAssertGreaterThan(layout.pieceRanges.last?.count ?? 0, 1)
        for (w, span) in layout.pieceRanges.enumerated() {
            let pieces = layout.pieces[span]
            XCTAssertEqual(pieces.map(\.text).joined(), words[w])
            var count = 0
            for piece in pieces {
                XCTAssertEqual(piece.word, w)
                XCTAssertEqual(piece.characterOffset, count)
                count += piece.characterCount
            }
            XCTAssertEqual(count, words[w].count)
            XCTAssertEqual(layout.wordRects[w], pieces.reduce(CGRect.null) { $0.union($1.rect) })
        }
    }

    func testRightToLeftHighlightInTheFrameAt4K() throws {
        let size = CGSize(width: 3840, height: 2160)
        let title = TitleContent(text: "שלום עולם", size: 0.055, alignment: .trailing, highlight: RGBA(0, 1, 0))
        let layout = TitleLayout(title, size: size)
        XCTAssertEqual(layout.wordRects.count, 2)
        let first = try XCTUnwrap(layout.wordRects.first)
        let last = try XCTUnwrap(layout.wordRects.last)
        XCTAssertGreaterThan(first.midX, last.midX)
        XCTAssertLessThanOrEqual(first.maxX, size.width * 0.95)
        let state = TitleFrameState(words: [TitleWordState(highlight: 1), TitleWordState()])
        let image = try XCTUnwrap(TitleRenderer().image(title, size: size, state: state))
        XCTAssertEqual(image.extent, CGRect(origin: .zero, size: size))
        // Sample the first logical word only, from the visual right of the line.
        let area = CGRect(x: first.minX, y: size.height - first.maxY, width: first.width, height: first.height)
        let data = try pixels(image, in: area)
        XCTAssertTrue(stride(from: 0, to: data.count, by: 4).contains {
            data[$0] < 50 && data[$0 + 1] > 200 && data[$0 + 2] < 50
        })
    }

    func testEmojiFallbackKeepsNeighbouringLetterOutlines() throws {
        let size = CGSize(width: 640, height: 360)
        let title = TitleContent(text: "GO🔥", size: 0.2, outline: RGBA(0, 0, 1))
        let renderer = TitleRenderer()
        let image = try XCTUnwrap(renderer.image(title, size: size, state: TitleFrameState()))
        let data = try pixels(image, in: image.extent)
        let offsets = stride(from: 0, to: data.count, by: 4)
        XCTAssertTrue(offsets.contains { data[$0] < 40 && data[$0 + 1] < 40 && data[$0 + 2] > 200 })
        XCTAssertTrue(offsets.contains { data[$0] > 200 && data[$0 + 1] > 50 && data[$0 + 2] < 100 })
    }

    func testCaptionCompositionLooksUpEveryTitleAcrossReorderedMedia() throws {
        var p = Project(name: "Interview")
        let words = ["שלום", "👨‍👨‍👧‍👦", "cafe\u{301}", "明天见"]
        let lines = (0..<64).map { n in
            (text: words[n % words.count], range: TimeRange(start: Time(seconds: Double(n)), duration: Time(seconds: 1)))
        }
        let id = try p.addCaptions(lines)
        p.media.reverse()
        let library = MediaLibrary(folder: FileManager.default.temporaryDirectory)
        let built = try XCTUnwrap(CompositionBuilder.build(p, library: library, filler: nil))
        let instructions = built.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
        let drawn = instructions.flatMap(\.layers).compactMap { layer -> String? in
            guard case .title(let title) = layer.source else { return nil }
            return title.text
        }
        XCTAssertEqual(drawn, lines.map(\.text))
        XCTAssertEqual(drawn, CaptionExport.cues(in: p, options: SubtitleOptions(trackID: id)).map(\.text))
    }

    func testOneFrameSplitKeepsStarredCaptionVisibleInPreviewAndFinalComposition() throws {
        var p = Project(name: "Closing word")
        let style = try XCTUnwrap(CaptionStyle.presets.first { $0.id == "clean" }).style
        let rate = p.settings.frameRate, size = CGSize(width: 640, height: 360)
        let end = rate.time(ofFrame: 30)
        let word = TranscribedWord(text: "s*****", start: .zero, duration: end)
        let line = TimedCaption(text: word.text, range: TimeRange(start: .zero, duration: end), words: [word])
        try CaptionTimelineBounds.add([line], style: style, to: &p)
        let original = try XCTUnwrap(p.captionTracks.first?.clips.first)
        let cut = try p.split(original.id, at: end - rate.frame)
        let library = MediaLibrary(folder: FileManager.default.temporaryDirectory)
        let renderer = TitleRenderer()
        var frames: [[UInt8]] = []
        for preview in [true, false] {
            let built = try XCTUnwrap(CompositionBuilder.build(p, library: library, filler: nil,
                                                              media: preview ? .originals(library) : nil))
            let instructions = built.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
            let layer = try XCTUnwrap(instructions.flatMap(\.layers).first { $0.clip.id == cut.right })
            guard case .title(let title) = layer.source else { return XCTFail("Missing caption") }
            XCTAssertEqual(title.text, "s*****")
            let image = try XCTUnwrap(renderer.image(title, size: size, preview: preview) {
                title.layout(at: .zero, clipDuration: layer.clip.duration, wordClockOffset: layer.clip.sourceStart)
            })
            let data = try pixels(image, in: image.extent)
            XCTAssertTrue(stride(from: 3, to: data.count, by: 4).contains { data[$0] > 128 })
            frames.append(data)
        }
        XCTAssertEqual(frames.first, frames.last)
    }
}
