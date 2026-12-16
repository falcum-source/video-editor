import AVFoundation
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class TrackingAnchorTests: XCTestCase {
    func testPortraitInspectorAndTrackerUseTheDisplayedSideOfFrameBoundaries() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await SampleMedia.makeVideo(at: url, width: 320, height: 180, seconds: 1, color: SampleMedia.demoGreen)
        let loaded = await MediaLibrary.open(url)
        let entry = try XCTUnwrap(loaded)
        let reader = try FrameReader(asset: entry.asset, track: XCTUnwrap(entry.video), naturalSize: entry.naturalSize,
                                     preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0),
                                     longSide: 320, context: CIContext())
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        let cursor = Time(seconds: 0.5)
        let displayed = try reader.trackingAnchor(XCTUnwrap(TrackingWindow(clip: clip, at: cursor)))
        XCTAssertEqual(displayed.time, cursor)
        XCTAssertEqual(CVPixelBufferGetWidth(displayed.buffer), 180)
        XCTAssertEqual(CVPixelBufferGetHeight(displayed.buffer), 320)
        clip.reversed = true
        let reversed = try reader.trackingAnchor(XCTUnwrap(TrackingWindow(clip: clip, at: cursor)))
        XCTAssertEqual(reversed.time, cursor - FrameRate.fps30.frame)

        // Sampling before the upright conversion must preserve Vision's cadence.
        let frames = try VisionAnalysis.detectFaces(reader, range: clip.sourceRange, perSecond: 15) { _ in }
        let expected = stride(from: Int64(0), to: 30, by: 2).map { FrameRate.fps30.time(ofFrame: $0) }
        XCTAssertEqual(frames.map(\.time), expected)
    }
}
