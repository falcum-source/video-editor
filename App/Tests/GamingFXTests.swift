import CoreImage
import EditorCore
import XCTest
@testable import Editor

/// The gaming effects and transitions drawn on made-up pictures, and presets through the model.
final class GamingFXTests: XCTestCase {
    private let context = CIContext()
    private let size = CGSize(width: 320, height: 180)

    /// Colours that change across and up, so moves, splits and flips change pixels.
    private var picture: CIImage {
        let frame = CGRect(origin: .zero, size: size)
        let across = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: size.width, y: size.height),
            "inputColor0": CIColor(red: 0.9, green: 0.1, blue: 0.2), "inputColor1": CIColor(red: 0.1, green: 0.3, blue: 0.9),
        ])!.outputImage!
        return across.cropped(to: frame)
    }

    private func rendered(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: CGRect(origin: .zero, size: size))
    }

    func testKernelsAreInTheApp() {
        XCTAssertNotNil(GamingEffectRenderer.rgbSplitKernel)
        XCTAssertNotNil(GamingEffectRenderer.glitchKernel)
        XCTAssertNotNil(GamingEffectRenderer.vhsKernel)
        XCTAssertNotNil(GamingEffectRenderer.mirrorKernel)
        XCTAssertNotNil(GamingEffectRenderer.lensKernel)
        XCTAssertNotNil(GamingEffectRenderer.spinBlurKernel)
        XCTAssertNotNil(GamingEffectRenderer.lumaRevealKernel)
        XCTAssertNotNil(GamingEffectRenderer.invertKernel)
        XCTAssertNotNil(GamingEffectRenderer.flashKernel)
        XCTAssertNotNil(GamingEffectRenderer.letterboxKernel)
        XCTAssertNotNil(GamingEffectRenderer.cropKernel)
        XCTAssertNotNil(GamingEffectRenderer.tintKernel)
    }

    func testEveryEffectDrawsTheSameFrameForTheSameTime() {
        let input = picture
        // Remove background needs Vision's models, which the simulator may lack: drawn, but not compared.
        for kind in EffectKind.gaming {
            let effect = Effect(kind: kind)
            let context = EffectRenderer.Context(pixelScale: 1, sourceTime: Time(seconds: 0.4))
            let a = EffectRenderer.apply([effect], to: input, context)
            let b = EffectRenderer.apply([effect], to: input, context)
            XCTAssertEqual(a.extent, input.extent, "\(kind)")
            guard kind != .removeBackground else { continue }
            let first = rendered(a), second = rendered(b)
            XCTAssertNotNil(first, "\(kind)")
            XCTAssertEqual(first?.dataProvider?.data as Data?, second?.dataProvider?.data as Data?, "\(kind)")
        }
    }

    func testTransitionsShowTheRightClip() {
        let input = picture
        for kind in TransitionKind.allCases where !TransitionKind.older.contains(kind) {
            for p in [0.0, 0.25, 0.5, 0.75, 1.0] {
                let out = TransitionRenderer.apply(input, kind: kind, role: .outgoing, progress: p, size: size, time: Time(seconds: p))
                let into = TransitionRenderer.apply(input, kind: kind, role: .incoming, progress: p, size: size, time: Time(seconds: p))
                // Something is always drawn, and at the very end it is the incoming clip.
                XCTAssertTrue(out != nil || into != nil, "\(kind) \(p)")
                if p == 1, let into { XCTAssertNotNil(rendered(into), "\(kind)") }
                for image in [out, into].compactMap({ $0 }) {
                    XCTAssertFalse(image.extent.isInfinite, "\(kind) \(p)")
                }
            }
            XCTAssertNotNil(TransitionRenderer.apply(input, kind: kind, role: .outgoing, progress: 0, size: size, time: .zero),
                            "\(kind)")
        }
    }

    func testPresetIsOneUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fx-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        await MainActor.run {
            guard let clip = model.project.tracks.first(where: { $0.kind == .video })?.clips.first else {
                return XCTFail("no video clip in the demo project")
            }
            let before = clip.effects.count
            XCTAssertTrue(model.applyEffectPreset(EffectPreset.builtIn("glitchHit")!, to: clip.id))
            XCTAssertEqual(model.project.clip(clip.id)?.effects.count, before + 2)
            XCTAssertEqual(model.undoName, "Glitch hit")
            model.undo()
            XCTAssertEqual(model.project.clip(clip.id)?.effects.count, before)
            model.close()
        }
    }

    func testTemplatePreviewAndSlowMoPresetAreOneUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tpl-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        await MainActor.run {
            XCTAssertEqual(EditorModel.templateCategories.flatMap { EditorModel.graphicTemplates(in: $0) }.count,
                           EditorModel.graphicTemplates.count)
            XCTAssertEqual(EditorModel.searchTemplates("kill").first, .killFeed)
            let parts = model.templatePreview(.lowerThird)
            XCTAssertEqual(parts.count, 3)
            guard let clip = model.project.tracks.first(where: { $0.kind == .video })?.clips.first else {
                return XCTFail("no video clip in the demo project")
            }
            let before = clip.effects.count
            XCTAssertTrue(model.applyEffectPreset(EffectPreset.builtIn("slowMoPunch")!, to: clip.id))
            XCTAssertEqual(model.project.clip(clip.id)?.effects.count, before + 2)
            XCTAssertNotNil(model.project.clip(clip.id)?.speedRamp)
            XCTAssertEqual(model.undoName, "Slow-mo punch")
            model.undo()
            XCTAssertEqual(model.project.clip(clip.id)?.effects.count, before)
            XCTAssertNil(model.project.clip(clip.id)?.speedRamp)
            model.close()
        }
    }
}

extension GamingFXTests {
    private var cropInput: CIImage {
        CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5))
            .cropped(to: CGRect(x: -20, y: 10, width: 100, height: 50))
    }

    private func cropPixel(_ image: CIImage, _ x: Int, _ y: Int) -> SIMD4<Float> {
        var rgba = SIMD4<Float>.zero
        context.render(image, toBitmap: &rgba, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return rgba
    }

    func testCropKeepsExtentAndRevealsLowerLayerWhenSidesOverlap() {
        let input = cropInput
        let c = EffectRenderer.Context(pixelScale: 1, sourceTime: .zero)
        var crop = Effect(kind: .crop)
        crop.parameters["feather"]?.value = 0.5
        XCTAssertTrue(EffectRenderer.apply([crop], to: input, c) === input)
        crop.parameters["feather"]?.value = 0
        crop.parameters["left"]?.value = 0.25
        crop.parameters["right"]?.value = 0.2
        crop.parameters["top"]?.value = 0.2
        crop.parameters["bottom"]?.value = 0.1
        let kept = EffectRenderer.apply([crop], to: input, c)
        XCTAssertEqual(kept.extent, input.extent)
        for (x, y) in [(4, 30), (60, 30), (20, 14), (20, 50)] {
            XCTAssertEqual(cropPixel(kept, x, y), .zero)
        }
        for (x, y) in [(5, 15), (59, 49)] {
            XCTAssertEqual(cropPixel(kept, x, y).w, 0.5, accuracy: 0.002)
        }
        crop.parameters["right"]?.value = 0.9
        let empty = EffectRenderer.apply([crop], to: input, c)
        XCTAssertEqual(empty.extent, input.extent)
        XCTAssertEqual(cropPixel(empty, 30, 30), .zero)
        let underneath = CIImage(color: .white).cropped(to: input.extent)
        XCTAssertEqual(cropPixel(empty.composited(over: underneath), 30, 30).y, 1, accuracy: 0.002)
    }

    func testLargeCropFeatherOnNarrowStripRetainsPremultipliedColour() {
        var crop = Effect(kind: .crop)
        crop.parameters["left"]?.value = 0.45
        crop.parameters["right"]?.value = 0.45
        crop.parameters["feather"]?.value = 0.5
        let c = EffectRenderer.Context(pixelScale: 1, sourceTime: .zero)
        let output = EffectRenderer.apply([crop], to: cropInput, c)
        // A 10-pixel strip with 25 pixels of feather. At x=29.5, t=(4.5+0.5)/25.
        let centre = cropPixel(output, 29, 34)
        XCTAssertEqual(centre.w, 0.052, accuracy: 0.002)
        XCTAssertEqual(centre.x, centre.w, accuracy: 0.002)
        XCTAssertLessThan(cropPixel(output, 26, 34).w, centre.w)
        XCTAssertEqual(cropPixel(output, 24, 34), .zero)
    }

    func testKeyframedCropWipeMatchesPreviewAndExportAtFractionalEdge() {
        var crop = Effect(kind: .crop)
        crop.parameters["left"]?.keyframes = [
            Keyframe(time: .zero, value: 0.25), Keyframe(time: Time(seconds: 1), value: 0.5),
        ]
        let layer = FrameLayer(source: .still(URL(fileURLWithPath: "/photo.png")),
                               clip: Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 2), effects: [crop]))
        XCTAssertTrue(layer.animatesColorOrEffects)
        for (time, expected) in [(0.0, 0.5), (0.5, 0.25), (1.0, 0.0)] {
            for finalQuality in [false, true] {
                let c = EffectRenderer.Context(pixelScale: finalQuality ? 1 : 0.5, sourceTime: Time(seconds: time),
                                               finalQuality: finalQuality)
                let output = EffectRenderer.apply([crop], to: cropInput, c)
                XCTAssertEqual(output.extent, cropInput.extent)
                XCTAssertEqual(cropPixel(output, 17, 30).w, Float(expected), accuracy: 0.002)
            }
        }
    }
}
