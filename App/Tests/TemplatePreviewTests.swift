import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class TemplatePreviewTests: XCTestCase {
    private let size = CGSize(width: 200, height: 100)
    private let length = Time(seconds: 8)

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
