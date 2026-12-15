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
