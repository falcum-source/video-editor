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
        XCTAssertNil(cyan.glow)
        XCTAssertEqual(cyan.shadow, red.shadow)
        // The soft shadow is neutral for both speakers. Their silhouette
        // must agree even at partially transparent antialiased edges.
        XCTAssertEqual(a.map(\.w), b.map(\.w))
        var custom = cyan
        custom.glow = cyan.outline
        XCTAssertFalse(b == (try draw(custom, preview: true)))
        XCTAssertTrue(b == (try draw(cyan, preview: true)))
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
        let opening = try frame(TitleWordState(scale: 1.05, blur: 1))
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
                let state = TitleFrameState(words: [TitleWordState(scale: 1.05, blur: 1)])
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

    func testSnapClockControlsBlurEvenAtTheSameScale() throws {
        let renderer = TitleRenderer()
        let frame = CGRect(x: 300, y: 220, width: 680, height: 280)
        var ordinary = TitleContent(text: "READY", size: 0.12)
        ordinary.animation = TitleAnimation(inStyle: .snap, inDuration: GameDialogue.pop)
        var dialogue = GameDialogue.title(for: 0)
        dialogue.text = ordinary.text
        for title in [ordinary, dialogue] {
            var state = title.layout(at: .zero, clipDuration: Time(seconds: 1))
            XCTAssertTrue(state.blur == 1 || state.words.first?.blur == 1)
            func pixels(_ current: TitleFrameState) throws -> [SIMD4<UInt8>] {
                samples(try XCTUnwrap(renderer.image(title, size: size, state: current)), within: frame)
            }
            let opening = try pixels(state)
            state.blur = 0
            for i in state.words.indices { state.words[i].blur = 0 }
            let sharp = try pixels(state)
            XCTAssertFalse(sharp == opening)
            XCTAssertTrue(sharp == (try pixels(state)))
        }
    }

    func testEditedDepthShadowGlowAndPartialLettersInWarmCache() throws {
        let renderer = TitleRenderer()
        var title = TitleContent(text: "MMMMMM", size: 0.12, shadow: RGBA(0, 1, 0),
                                 shadowRadius: 0, shadowOffsetX: -0.55, shadowOffsetY: 0,
                                 extrude: RGBA(1, 0, 0), extrudeOffsetX: 0.55, extrudeOffsetY: 0)
        let word = try XCTUnwrap(TitleLayout(title, size: size).wordRects.first)
        let frame = CGRect(x: word.minX - 100, y: size.height / 2 - 120, width: word.width + 200, height: 240).integral
        let state = TitleFrameState(words: [TitleWordState(visibleCharacters: 1)])
        func pixels() throws -> [SIMD4<UInt8>] {
            samples(try XCTUnwrap(renderer.image(title, size: size, state: state)), within: frame)
        }
        let first = try pixels()
        XCTAssertTrue(first.contains { $0.x > 240 && $0.y < 5 && $0.z < 5 })
        XCTAssertTrue(first.contains { $0.y > 240 && $0.x < 5 && $0.z < 5 })
        title.glow = RGBA(0, 0, 1)
        title.glowRadius = 0.35
        let glow = try pixels()
        XCTAssertTrue(glow.contains { $0.z > 10 && $0.x < 5 && $0.y < 5 })
        for i in glow.indices where i % Int(frame.width) > Int(frame.width * 0.6) {
            if glow[i].w != 0 { return XCTFail("An unrevealed letter cast a shadow") }
        }
        title.extrudeOffsetX = -0.5
        XCTAssertFalse(glow == (try pixels()))
        title.extrudeOffsetX = 0.55
        title.glowRadius = 0.1
        XCTAssertFalse(glow == (try pixels()))
        title.glow = nil
        XCTAssertTrue(first == (try pixels()))
    }

    func testLegacyDepthAndEditedDialogueLayersStayIndependent() throws {
        let renderer = TitleRenderer()
        var title = GameDialogue.title(for: 1)
        title.text = "ÉCOUTE!"
        let frame = CGRect(x: 300, y: 230, width: 680, height: 260)
        func draw() throws -> [SIMD4<UInt8>] {
            samples(try XCTUnwrap(renderer.image(title, size: size, state: TitleFrameState())), within: frame)
        }
        let original = try draw()
        title.shadow = nil
        let noShadow = try draw()
        XCTAssertFalse(original == noShadow)
        title.glow = nil
        XCTAssertFalse(noShadow == (try draw()))
        title.animation.inStyle = .wordPop
        title.shadow = title.extrude
        title.extrude = nil
        title.shadowRadius = 0
        title.shadowOffsetX = 0.05
        title.shadowOffsetY = 0.05
        XCTAssertTrue(GameDialogue.matches(title))
        let legacy = try draw()
        XCTAssertTrue(legacy.contains { $0.w > 245 && $0.x < 70 && $0.y > 60 && $0.y < 155 && $0.z > $0.y })
        XCTAssertTrue(legacy.contains { (10...140).contains($0.w) && Int($0.z) > Int($0.x) + 5 })
    }
}
