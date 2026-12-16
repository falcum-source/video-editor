import EditorCore
import UIKit
import XCTest
@testable import Editor

final class TimelineZoomTests: XCTestCase {
    @MainActor
    func testMomentumDefersKeyboardZoomUntilTheCurrentSurfaceCanApplyIt() {
        let zoom = TimelineZoom()
        let current = TimelineSurface(frame: .zero)
        current.attach(zoom)
        zoom.request(.fit)
        XCTAssertTrue(zoom.takeRequests(for: current, ready: false).isEmpty)
        XCTAssertTrue(zoom.hasRequests)
        zoom.request(.wider)
        XCTAssertTrue(zoom.takeRequests(for: current, ready: false).isEmpty)
        XCTAssertEqual(zoom.takeRequests(for: current), [.fit, .wider])
        XCTAssertFalse(zoom.hasRequests)
        XCTAssertTrue(zoom.takeRequests(for: current).isEmpty)
    }

    @MainActor
    func testDeferredZoomCannotFollowAnEditorOrSequenceSwitch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = Project(name: "Zoom")
        try project.insertTitle(TitleContent(text: "Main"), inTrack: project.videoTracks[0].id, at: .zero)
        let sequence = try project.newSequence(name: "Inset")
        let model = EditorModel(project: project, store: store, exportOnly: true)
        let other = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release(); other.release() }
        let zoom = TimelineZoom()
        let current = TimelineSurface(frame: .zero)
        current.attach(zoom)
        zoom.request(.fit, in: model)
        XCTAssertTrue(zoom.takeRequests(for: current, in: model, ready: false).isEmpty)
        XCTAssertTrue(zoom.hasRequests)
        model.timelinePath = [sequence]
        XCTAssertTrue(zoom.takeRequests(for: current, in: model, ready: false).isEmpty)
        XCTAssertFalse(zoom.hasRequests)
        model.timelinePath = []
        XCTAssertTrue(zoom.takeRequests(for: current, in: model).isEmpty)
        zoom.request(.narrower, in: model)
        XCTAssertTrue(zoom.takeRequests(for: current, in: other).isEmpty)
        zoom.request(.wider, in: other)
        XCTAssertEqual(zoom.takeRequests(for: current, in: other), [.wider])
    }
}
