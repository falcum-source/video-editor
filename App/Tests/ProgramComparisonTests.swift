import EditorCore
import XCTest
@testable import Editor

final class ProgramComparisonTests: XCTestCase {
    func testSplitSliderNeverLeavesItsTouchBounds() {
        for w in [240, 512, 1320] {
            for h in [135, 678, 1800] {
                for pixels in [CGSize(width: 720, height: 1280), CGSize(width: 3840, height: 2160)] {
                    let room = CGSize(width: w, height: h)
                    let fitted = ProgramFraming(room: room, pixels: pixels, displayScale: 2, position: .fit)
                    let layout = ProgramComparisonLayout(frame: fitted, mode: .split)
                    XCTAssertEqual(layout.before, layout.after)
                    XCTAssertEqual(layout.after, fitted.picture)
                    XCTAssertTrue(layout.canDrag)
                    for x in stride(from: -100, to: w + 110, by: 5) {
                        let f = layout.fraction(at: CGFloat(x))
                        let grip = layout.gripCentre(at: f)
                        XCTAssertEqual(f, layout.fraction(at: layout.divider(at: f)), accuracy: 1e-8)
                        XCTAssertGreaterThanOrEqual(f, 0.02)
                        XCTAssertLessThanOrEqual(f, 0.98)
                        XCTAssertGreaterThanOrEqual(grip - 22, layout.before.minX - 0.0001)
                        XCTAssertLessThanOrEqual(grip + 22, layout.before.maxX + 0.0001)
                    }
                }
            }
        }
    }

    func testPairedViewFitsTwoMatchingPicturesWithoutChangingThePlayerSize() {
        for room in [CGSize(width: 215, height: 117), CGSize(width: 782, height: 500), CGSize(width: 1193, height: 258)] {
            for pixels in [CGSize(width: 720, height: 1280), CGSize(width: 3840, height: 2160)] {
                let fit = ProgramFraming(room: room, pixels: pixels, displayScale: 2, position: .fit)
                let layout = ProgramComparisonLayout(frame: fit, mode: .sideBySide)
                XCTAssertEqual(layout.before.size, layout.after.size)
                XCTAssertEqual(layout.after.midX, room.width / 2 + layout.offset.width, accuracy: 1e-8)
                XCTAssertEqual(layout.after.width, fit.fit.width * layout.scale, accuracy: 1e-8)
                XCTAssertEqual(layout.after.height, fit.fit.height * layout.scale, accuracy: 1e-8)
                XCTAssertLessThanOrEqual(layout.before.maxX + 4, layout.after.minX + 0.0001)
                XCTAssertEqual(layout.before.minX + layout.after.maxX, room.width, accuracy: 1e-8)
                XCTAssertFalse(layout.canDrag)
            }
        }
    }

    func testOriginalIsScopedToOneClipRevisionAndReplacedByZoom() throws {
        let sample = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sample) }
        let project = UUID()
        let item = MediaItem(name: "Room", kind: .video, fileName: "room.mov", duration: Time(seconds: 2))
        let clip = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        func request(_ id: UUID, _ selection: Clip, _ source: ComparisonSource) throws -> ComparisonRequest {
            let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(sample))
            return ComparisonRequest(source: source, projectID: id, path: [], settings: ProjectSettings(),
                                     clip: selection, item: item, time: .zero, url: sample, revision: revision,
                                     load: nil, reverseLoad: nil)
        }
        try Data([1]).write(to: sample)
        let view = ProgramInspection()
        let r = try request(project, clip, .original)
        view.comparison.show(.split, request: r)
        let choice = try XCTUnwrap(view.comparison.choice)
        XCTAssertTrue(choice.matches(r))
        view.comparison.share = 0.26
        view.set(.fit)
        view.comparison.show(.sideBySide, request: r)
        view.comparison.show(.split, request: r)
        XCTAssertEqual(view.comparison.share, 0.26)
        XCTAssertTrue(view.comparison.canReuse(r))
        XCTAssertFalse(try choice.matches(request(UUID(), clip, .original)))
        XCTAssertFalse(try choice.matches(request(project, clip, .withoutColour)))
        let copy = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        XCTAssertFalse(try choice.matches(request(project, copy, .original)))
        try Data([2]).write(to: sample, options: .atomic)
        XCTAssertFalse(try choice.matches(request(project, clip, .original)))
        XCTAssertFalse(try view.comparison.canReuse(request(project, clip, .original)))
        XCTAssertTrue(try view.comparison.canReuse(request(project, clip, .withoutColour)))
        view.choose(2)
        XCTAssertNil(view.comparison.choice)
    }
}
