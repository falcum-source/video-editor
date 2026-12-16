import CoreImage
import EditorCore
import UIKit
import XCTest
@testable import Editor

final class DialogueDrawingTests: XCTestCase {
    private let size = CGSize(width: 1280, height: 720)

    private func samples(_ image: CIImage, within rect: CGRect? = nil) -> [SIMD4<UInt8>] {
        let bounds = (rect ?? image.extent).integral.intersection(image.extent)
        let width = Int(bounds.width), height = Int(bounds.height)
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        pixels.withUnsafeMutableBytes { bytes in
            if let address = bytes.baseAddress {
                ColorFrames.context.render(image, toBitmap: address, rowBytes: width * 4, bounds: bounds,
                                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            }
        }
        return pixels
    }

    func testHeavyCapHeightSingleLineAndPunctuationOnTallAndWideCanvases() throws {
        var title = GameDialogue.title(for: 0)
        title.text = "oh!"
        let short = TitleLayout(title, size: size)
        XCTAssertTrue(short.dialogue)
        XCTAssertEqual(short.fontSize / size.height, 0.055, accuracy: 0.002)
        let letterHeight = try XCTUnwrap(short.pieces.first).path.boundingBoxOfPath.height
        XCTAssertEqual(letterHeight / size.height, 0.055, accuracy: 0.005)
        title.text = "déjà\nvu... LEAVIN'!?"
        for canvas in [size, CGSize(width: 390, height: 844), CGSize(width: 1080, height: 1920)] {
            let layout = TitleLayout(title, size: canvas)
            XCTAssertEqual(layout.lines.count, 1)
            XCTAssertEqual(layout.pieces.map(\.text), ["DÉJÀ", "VU...", "LEAVIN'!?"])
            XCTAssertEqual(layout.wordRects.count, 3)
            XCTAssertGreaterThanOrEqual(layout.textBounds.minX, canvas.width * 0.06 - 1)
            XCTAssertLessThanOrEqual(layout.textBounds.maxX, canvas.width * 0.94 + 1)
            if canvas.height > canvas.width {
                XCTAssertLessThan(layout.fontSize / canvas.height, 0.055)
            }
        }
    }

    func testSpeakerDepthGlowAndOrdinaryTitleStayIsolatedInWarmCaches() throws {
        let renderer = TitleRenderer()
        var red = GameDialogue.title(for: 0), cyan = GameDialogue.title(for: 1)
        red.text = "OH!"
        cyan.text = red.text
        var ordinary = red
        ordinary.animation = .none
        XCTAssertFalse(GameDialogue.matches(ordinary))
        func draw(_ title: TitleContent, preview: Bool) throws -> [SIMD4<UInt8>] {
            let frame = try XCTUnwrap(renderer.image(title, size: size, preview: preview) { TitleFrameState() })
            return samples(frame)
        }
        let plain = try draw(ordinary, preview: true)
        let a = try draw(red, preview: true)
        let b = try draw(cyan, preview: true)
        XCTAssertFalse(plain == a)
        XCTAssertTrue(a.contains { $0.w == 255 && $0.x > 245 && $0.y > 245 && $0.z > 245 })
        XCTAssertTrue(a.contains { $0.w == 255 && $0.x > 190 && $0.y < 60 && $0.z < 70 })
        XCTAssertTrue(a.contains { $0.w > 245 && (45...170).contains($0.x) && $0.y < 40 && $0.z < 50 })
        XCTAssertTrue(b.contains { $0.w == 255 && $0.x < 70 && $0.y > 165 && $0.z > 185 })
        let glow = b.filter { (10...140).contains($0.w) && Int($0.z) > Int($0.x) + 5 }
        XCTAssertGreaterThan(glow.count, 100)
        XCTAssertTrue(a.contains { (4...100).contains($0.w) && $0.x < 3 && $0.y < 3 && $0.z < 3 })
        XCTAssertTrue(a == (try draw(red, preview: false)))
        XCTAssertTrue(b == (try draw(cyan, preview: false)))
        XCTAssertTrue(plain == (try draw(ordinary, preview: false)))
    }

    func testOnlySpokenWordPopsAndSettledPixelsReturn() throws {
        let renderer = TitleRenderer()
        var title = GameDialogue.title(for: 0)
        title.text = "HERE WATCH"
        let layout = TitleLayout(title, size: size)
        func frame(_ second: TitleWordState) throws -> CIImage {
            let state = TitleFrameState(words: [TitleWordState(), second])
            return try XCTUnwrap(renderer.image(title, size: size, state: state))
        }
        let hidden = try frame(TitleWordState(opacity: 0))
        let opening = try frame(TitleWordState(scale: 1.05))
        let settled = try frame(TitleWordState())
        func interior(_ word: CGRect) -> CGRect {
            CGRect(x: word.minX + word.width * 0.2, y: size.height - word.maxY,
                   width: word.width * 0.6, height: word.height)
        }
        let first = interior(try XCTUnwrap(layout.wordRects.first))
        let second = interior(try XCTUnwrap(layout.wordRects.last))
        XCTAssertTrue(samples(hidden, within: second).allSatisfy { $0.w == 0 })
        XCTAssertTrue(samples(opening, within: first) == samples(settled, within: first))
        XCTAssertFalse(samples(opening, within: second) == samples(settled, within: second))
        XCTAssertTrue(samples(settled) == samples(try frame(TitleWordState())))
    }

    func testHeldWordsReuseGraphAcrossPreviewAndExportAndOnlyFadeOnce() throws {
        let renderer = TitleRenderer()
        var title = GameDialogue.title(for: 1)
        title.text = "ÉCOUTE!"
        let held = TitleFrameState(words: [TitleWordState()])
        let preview = try XCTUnwrap(renderer.image(title, size: size, preview: true) { held })
        let exported = try XCTUnwrap(renderer.image(title, size: size, preview: false) { held })
        XCTAssertTrue(preview === exported)
        var fade = held
        fade.opacity = 0.5
        let faded = try XCTUnwrap(renderer.image(title, size: size, state: fade))
        let row = CGRect(x: 0, y: size.height / 2, width: size.width, height: 1)
        let alpha = samples(faded, within: row).map(\.w).max() ?? 0
        XCTAssertTrue((126...129).contains(alpha))
        let restored = try XCTUnwrap(renderer.image(title, size: size, state: held))
        XCTAssertTrue(restored === preview)
        renderer.clear()
        let refreshed = try XCTUnwrap(renderer.image(title, size: size, state: held))
        XCTAssertFalse(refreshed === preview)
    }

    func testWideGlyphPopInExtendedLinearOutputAt4K() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        for canvas in [CGSize(width: 3840, height: 2160), CGSize(width: 2160, height: 3840)] {
            for speaker in [0, 1] {
                var title = GameDialogue.title(for: speaker)
                title.text = "ÉÇÀＷＩＤＥ！決勝戦ＷＩＤＥ！ÉÇÀ"
                let layout = TitleLayout(title, size: canvas)
                XCTAssertEqual(layout.lines.count, 1)
                XCTAssertEqual(layout.pieces.map(\.text).joined(), title.displayText)
                let state = TitleFrameState(words: [TitleWordState(scale: 1.05)])
                let image = try XCTUnwrap(TitleRenderer().image(title, size: canvas, state: state))
                XCTAssertEqual(image.extent, CGRect(origin: .zero, size: canvas))
                // One float scanline checks the outermost visible glyphs without
                // allocating a 127 MiB readback in the test process.
                let row = CGRect(x: 0, y: canvas.height / 2, width: canvas.width, height: 1)
                let width = Int(canvas.width)
                var pixels = [SIMD4<Float>](repeating: .zero, count: width)
                pixels.withUnsafeMutableBytes { bytes in
                    if let address = bytes.baseAddress {
                        ColorFrames.context.render(image, toBitmap: address, rowBytes: width * 16,
                                                   bounds: row, format: .RGBAf, colorSpace: space)
                    }
                }
                XCTAssertTrue(pixels.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite })
                XCTAssertTrue(pixels.contains { $0.w > 0.98 })
                let margin = Int(canvas.width * 0.05)
                XCTAssertTrue(pixels.prefix(margin).allSatisfy { $0.w < 0.01 })
                XCTAssertTrue(pixels.suffix(margin).allSatisfy { $0.w < 0.01 })
            }
        }
    }
}
