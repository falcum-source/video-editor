import AVFoundation
import Combine
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class ScopePreviewTests: XCTestCase {
    @MainActor
    func testOnlyTheScopeGraphReceivesFrameChanges() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = EditorModel(project: Project(name: "Scopes"), store: ProjectStore(root: root), exportOnly: true)
        let pixels = FramePixels(width: 1, height: 1, bytes: [128, 128, 128, 255])
        let frame = ScopeTap.scopes(of: pixels, kinds: [.waveform])
        var updates = 0, redraws = 0
        let graph = model.$scopes.dropFirst().sink { _ in updates += 1 }
        let editor = model.objectWillChange.sink { _ in redraws += 1 }
        withExtendedLifetime((graph, editor)) {
            for _ in 0..<100 { model.scopes = frame }
            XCTAssertEqual(updates, 100)
            XCTAssertEqual(redraws, 0)
        }
        model.showScopes([.histogram])
        XCTAssertNotNil(model.player.scopeDrawingChanged)
        model.showScopes([])
        XCTAssertNil(model.player.scopeDrawingChanged)
        XCTAssertNil(model.scopes)
    }

    func testHLGAndPQScopeReferenceWhiteMatchesWhenPaused() throws {
        for transfer in [TransferFunction.hlg, .pq] {
            var pixelBuffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            let status = CVPixelBufferCreate(nil, 32, 32, HDRRenderer.renderFormat, attributes as CFDictionary, &pixelBuffer)
            XCTAssertEqual(status, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            let color = try XCTUnwrap(CIColor(red: 1, green: 1, blue: 1, alpha: 1, colorSpace: HDRRenderer.linear2020))
            let bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
            let image = CIImage(color: color).cropped(to: bounds)
            let context = Compositor.hdrPreviewContext
            context.render(HDRRenderer.encode(image, transfer), to: buffer, bounds: bounds, colorSpace: nil)
            HDRRenderer.tag(buffer, transfer)
            let playing = try XCTUnwrap(ScopeTap.measure(buffer, context: context, kinds: [.histogram]))
            let paused = try XCTUnwrap(ScopeTap.measure(buffer, context: context, kinds: [.histogram], transfer: transfer))
            XCTAssertTrue(playing.toneMapped)
            XCTAssertEqual(playing.analysis, paused.analysis)
            let histogram = try XCTUnwrap(playing.analysis.histogram)
            // 203 nits maps near the top of the SDR scale, well above
            // the unconverted 75% HLG and 58% PQ signal levels.
            XCTAssertGreaterThan(histogram.luma[225...].reduce(0, +), 900)
        }
    }
}
