import EditorCore
import UIKit
import XCTest
@testable import Editor

final class TimelineZoomTests: XCTestCase {
    func testWideTimelineFitsEveryTrimModeAndCompleteClipboardGroups() {
        XCTAssertEqual(Set(TimelineToolStrip.modes), Set(TimelineTool.allCases))
        XCTAssertEqual(TimelineToolStrip.menuWidth, 696)
        XCTAssertEqual(TimelineToolStrip.inlineWidth, 864)
        for width in 1130...1600 {
            // Reserve Sequence, Main, multi-select, Link, zoom and Export.
            let available = CGFloat(width) - 80 - 88 - 44 - 44 - 132 - 44 - 2
            let required = available >= TimelineToolStrip.inlineWidth
                ? TimelineToolStrip.inlineWidth : TimelineToolStrip.menuWidth
            XCTAssertLessThanOrEqual(required, available)
        }
    }

    @MainActor
    func testTrimSelectionSurvivesRedockingAndRejectsOutgoingMenuActions() {
        let controls = TimelineZoom()
        let first = TimelineSurface(frame: .zero)
        first.attach(controls)
        first.chooseTool(.roll)
        XCTAssertEqual(controls.trimSelection.selected, .roll)
        let second = TimelineSurface(frame: .zero)
        second.attach(controls)
        first.chooseTool(.slip)
        XCTAssertEqual(controls.trimSelection.selected, .roll)
        second.chooseTool(.select, copy: true)
        XCTAssertNil(controls.trimSelection.selected)
        second.chooseTool(.select)
        XCTAssertEqual(controls.trimSelection.selected, .select)
    }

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
    func testButtonsKeepTheirLastFitAndFollowingStepsDuringASwipe() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Touch zoom")
        try project.insertTitle(TitleContent(text: "Main"), inTrack: project.videoTracks[0].id, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        let zoom = TimelineZoom()
        let surface = TimelineSurface(frame: CGRect(x: 0, y: 0, width: 390, height: 276))
        surface.attach(zoom)
        surface.update(model)
        surface.layoutIfNeeded()
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIScrollView }.first)
        surface.scrollViewWillBeginDragging(scroll)
        surface.scrollViewDidEndDragging(scroll, willDecelerate: true)
        surface.changeZoom(.narrower)
        surface.changeZoom(.fit)
        surface.changeZoom(.wider)
        XCTAssertTrue(zoom.hasRequests)
        XCTAssertTrue(zoom.takeRequests(for: surface, in: model, ready: false).isEmpty)
        surface.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(zoom.takeRequests(for: surface, in: model), [.fit, .wider])
        XCTAssertFalse(zoom.hasRequests)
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
