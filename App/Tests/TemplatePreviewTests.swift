import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class TemplatePreviewTests: XCTestCase {
    private let size = CGSize(width: 200, height: 100)
    private let length = Time(seconds: 8)

    func testLastFramePlacementMatchesWhatTheRendererCanShow() throws {
        for (w, h) in [(640, 360), (360, 640), (480, 480)] {
            let settings = ProjectSettings(width: w, height: h, frameRate: .ntsc60)
            let frame = settings.frameRate.frame
            for template in GraphicTemplate.allCases where template.defaultDuration == nil {
                let options = TemplateOptions.defaults(for: template)
                let parts = template.parts(options, aspect: Double(w) / Double(h), duration: frame)
                let image = TemplatePreviewRenderer.picture(parts: parts, size: CGSize(width: w, height: h),
                                                            time: .zero, duration: frame)
                let pixels = try XCTUnwrap(ScopeTap.shrink(image, context: ColorFrames.context, colorSpace: nil))
                let empty = pixels.bytes.allSatisfy { $0 == 0 }
                XCTAssertEqual(TemplatePlacementCheck.needsMoreTime(template, options: options, settings: settings,
                                                                   duration: frame), empty, template.title)
                XCTAssertFalse(TemplatePlacementCheck.needsMoreTime(template, options: options, settings: settings,
                                                                    duration: frame + frame), template.title)
            }
        }
    }

    func testOnlySettingsFollowTheClockAndNeverReadPastTheLastFrame() {
        let settings = ProjectSettings(width: 2160, height: 3840, frameRate: .fps30)
        func request(_ cropped: Bool, _ progress: Double) -> TemplatePreviewRequest {
            TemplatePreviewRequest(template: .countdown, options: .defaults(for: .countdown), settings: settings,
                                   duration: length, cropped: cropped, progress: progress)
        }
        XCTAssertEqual(request(true, 0), request(true, 1))
        XCTAssertEqual(request(true, 0).time, Time(seconds: 4))
        XCTAssertEqual(request(true, 0).size, CGSize(width: 360, height: 640))
        XCTAssertEqual(request(false, 0.25).time, Time(seconds: 2))
        XCTAssertEqual(request(false, 1).time, length - settings.frameRate.frame)
        XCTAssertEqual(request(false, -1).time, .zero)
        XCTAssertEqual(request(false, .nan).time, Time(seconds: 4))
    }

    func testClipPlacementRevealAndGalleryCropUseTheSameInk() throws {
        var part = try XCTUnwrap(GraphicTemplate.countdown.parts(.defaults(for: .countdown)).first)
        part.title = TitleContent(text: "")
        part.transform = ClipTransform(x: 0.2, y: 0.2, scale: 0.5)
        part.graphic = GraphicContent(shapes: [
            GraphicShape(kind: .rectangle, width: 0.8, height: 0.4,
                         gradient: GraphicGradient(colors: [.black, .white], angle: 0), revealFollowsClip: true),
        ])
        let halfway = TemplatePreviewRenderer.picture(parts: [part], size: size, time: Time(seconds: 4), duration: length)
        let whole = TemplatePreviewRenderer.picture(parts: [part], size: size, time: length, duration: length)
        // In editor coordinates the full rectangle spans x=100…180 and y=60…80.
        // A reveal clips its right side without moving the original gradient.
        XCTAssertEqual(pixel(halfway, 130, 70), pixel(whole, 130, 70))
        XCTAssertEqual(pixel(halfway, 130, 70)[3], 255)
        XCTAssertEqual(pixel(halfway, 150, 70)[3], 0)
        XCTAssertEqual(pixel(whole, 150, 70)[3], 255)
        XCTAssertEqual(pixel(halfway, 130, 30)[3], 0)
        let cg = try XCTUnwrap(ColorFrames.context.createCGImage(halfway, from: halfway.extent))
        let cropped = TemplatePreviewRenderer.trim(cg)
        XCTAssertEqual(cropped.width, 40, accuracy: 2)
        XCTAssertEqual(cropped.height, 20, accuracy: 2)
        XCTAssertEqual(pixel(CIImage(cgImage: cropped), 20, 10)[3], 255)
    }

    func testAnimatedCounterMatchesAnOutlinedTitleAtTheSampleTime() throws {
        var part = try XCTUnwrap(GraphicTemplate.countdown.parts(.defaults(for: .countdown)).first)
        part.transform = .identity
        part.graphic = GraphicContent(counter: GraphicCounter(mode: .countdown, format: .seconds))
        part.title = TitleContent(text: "", size: 0.4, outline: .black, shadow: .black,
                                  animation: TitleAnimation(inStyle: .fade))
        func pixels(_ part: TemplatePart, _ time: Time) throws -> [UInt8] {
            let image = TemplatePreviewRenderer.picture(parts: [part], size: size, time: time, duration: length)
            return try XCTUnwrap(ScopeTap.shrink(image, context: ColorFrames.context, colorSpace: nil)).bytes
        }
        XCTAssertTrue(try pixels(part, .zero).allSatisfy { $0 == 0 })
        let middle = try pixels(part, Time(seconds: 4))
        XCTAssertTrue(middle.contains { $0 != 0 })
        part.graphic = nil
        part.title.text = "4"
        XCTAssertEqual(try pixels(part, Time(seconds: 4)), middle)
    }

    func testTightRasterRetainsTheFullFrameShadowArrowheadAndPartialReveal() throws {
        // A transparent frame-sized shape forces the reference to use every pixel.
        let sentinel = GraphicShape(kind: .rectangle, width: 1, height: 1, fill: nil)
        let shadow = GraphicShadow(radius: 0.015, offsetX: -0.02, offsetY: 0.04)
        let arrow = GraphicShape(kind: .arrow, width: 0.44, rotation: 18, stroke: .white,
                                 strokeWidth: 0.025, shadow: shadow, arrowHead: 0.45)
        let bar = GraphicShape(kind: .roundedRectangle, width: 0.65, height: 0.05, rotation: -12,
                               cornerRadius: 0.5, stroke: .white, strokeWidth: 0.01,
                               shadow: shadow, revealFollowsClip: true)
        func pixels(_ shapes: [GraphicShape]) throws -> [UInt8] {
            let image = GraphicRenderer.shared.image(GraphicContent(shapes: shapes), size: size,
                                                      sourceTime: .zero, clipProgress: 0.6)
            return try XCTUnwrap(ScopeTap.shrink(image, context: ColorFrames.context, colorSpace: nil)).bytes
        }
        for shape in [arrow, bar] {
            let reference = try pixels([sentinel, shape])
            let trimmed = try pixels([shape])
            guard trimmed.count == reference.count else { return XCTFail("Unexpected raster dimensions") }
            let ink = stride(from: 3, to: reference.count, by: 4).filter { reference[$0] > 0 }
            XCTAssertFalse(ink.isEmpty)
            let state = shape.state(at: .zero, clipProgress: 0.6, frameWidth: 200, frameHeight: 100)
            let region = GraphicRasterBounds.rect(shape, state, frameHeight: 100)
            XCTAssertLessThan(region.height, size.height)
            XCTAssertTrue(ink.allSatisfy { trimmed[$0] > 0 }, "Lost coverage for \(shape.kind)")
        }
    }

    private func pixel(_ image: CIImage, _ x: Int, _ y: Int) -> [UInt8] {
        let rect = CGRect(x: x, y: Int(image.extent.height) - 1 - y, width: 1, height: 1)
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes {
            ColorFrames.context.render(image, toBitmap: $0.baseAddress!, rowBytes: 4, bounds: rect,
                                       format: .RGBA8, colorSpace: nil)
        }
        return bytes
    }
}
