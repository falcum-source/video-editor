import XCTest
@testable import Editor

final class FloatingPlacementTests: XCTestCase {
    func testMoveAtCornerCoalescesUntilFrameChanges() {
        var panels = PanelArrangement()
        panels.float(.controls)
        let placement = panels.floatingPlacement(for: .controls, in: CGSize(width: 1280, height: 916))
        var displayed: FloatingPreview?
        var writes = 0
        for step in (1...120) + Array((0..<120).reversed()) {
            let delta = CGSize(width: step, height: -step)
            let next = placement.preview(resizing: false, delta: delta)
            if next != displayed {
                displayed = next
                writes += 1
            }
            XCTAssertEqual(next.frame.maxX, min(1280, 1268 + CGFloat(step)))
            XCTAssertEqual(next.frame.minY, max(0, 12 - CGFloat(step)))
        }
        XCTAssertEqual(writes, 24)
        XCTAssertEqual(displayed?.frame, placement.frame)
    }

    func testResizeClampsAndReversesFromTheOriginalRectangle() {
        var panels = PanelArrangement()
        panels.float(.project)
        panels.place(.project, frame: CGRect(x: 500, y: 300, width: 320, height: 460))
        let layout = panels.floatingPlacement(for: .project, in: CGSize(width: 720, height: 500))
        XCTAssertEqual(layout.frame, CGRect(x: 400, y: 40, width: 320, height: 460))
        let small = layout.preview(resizing: true, delta: CGSize(width: -60, height: -240))
        XCTAssertEqual(small.frame, CGRect(x: 400, y: 40, width: 260, height: 220))
        XCTAssertEqual(small, layout.preview(resizing: true, delta: CGSize(width: -200, height: -300)))
        let reversal = layout.preview(resizing: true, delta: CGSize(width: -59, height: -239))
        XCTAssertEqual(reversal.frame, CGRect(x: 400, y: 40, width: 261, height: 221))
        XCTAssertNotEqual(layout.preview(resizing: true, delta: .zero), layout.preview(resizing: false, delta: .zero))
    }

    func testSingleAxisEditsInSmallWindowsPreserveTheOtherSavedAxis() throws {
        let large = CGSize(width: 1280, height: 916)
        let small = CGSize(width: 720, height: 420)
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        panels.float(.source)
        panels.place(.source, frame: CGRect(x: 910, y: 125, width: 320, height: 625))
        let start = panels.floatingPlacement(for: .source, in: small)
        let drag = start.preview(resizing: false, delta: CGSize(width: -45, height: 0)).frame
        panels.place(.source, frame: drag, from: start, in: small)
        XCTAssertEqual(panels.frame(for: .source, in: small), drag)
        XCTAssertEqual(panels.frame(for: .source, in: large), CGRect(x: 355, y: 125, width: 320, height: 625))

        panels.place(.source, frame: CGRect(x: 42, y: 165, width: 820, height: 350))
        let next = panels.floatingPlacement(for: .source, in: small)
        let resize = next.preview(resizing: true, delta: CGSize(width: 0, height: -60)).frame
        panels.place(.source, frame: resize, from: next, in: small)
        XCTAssertEqual(panels.frame(for: .source, in: small), resize)
        XCTAssertEqual(panels.frame(for: .source, in: large), CGRect(x: 42, y: 70, width: 820, height: 290))
    }

    func testMatchingClampedFramesCannotOverwriteNewerPositions() throws {
        let small = CGSize(width: 720, height: 420)
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        panels.float(.source)
        panels.place(.source, frame: CGRect(x: 910, y: 125, width: 320, height: 625))
        let start = panels.floatingPlacement(for: .source, in: small)
        let drag = start.preview(resizing: false, delta: CGSize(width: -45, height: 0)).frame
        panels.place(.source, frame: CGRect(x: 860, y: 155, width: 320, height: 700))
        let newer = panels
        XCTAssertEqual(panels.frame(for: .source, in: small), start.frame)
        panels.place(.source, frame: drag, from: start, in: small)
        XCTAssertEqual(panels, newer)
    }

    func testFloatingGestureCannotOverwriteAnotherWindowsMoveOrDock() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        let original = CGSize(width: 1280, height: 916)
        let narrow = CGSize(width: 720, height: 446)
        panels.float(.source)
        let start = panels.floatingPlacement(for: .source, in: original)
        let result = start.preview(resizing: false, delta: CGSize(width: -90, height: 40)).frame
        let initial = panels
        panels.place(.source, frame: result, from: start, in: narrow)
        XCTAssertEqual(panels, initial)
        panels.place(.source, frame: result, from: start, in: original)
        XCTAssertEqual(panels.frame(for: .source, in: original), result)
        let newer = panels
        panels.place(.source, frame: start.frame, from: start, in: original)
        XCTAssertEqual(panels, newer)
        let moved = panels.floatingPlacement(for: .source, in: original)
        panels.dock(.source)
        let docked = panels
        panels.place(.source, frame: start.frame, from: moved, in: original)
        XCTAssertEqual(panels, docked)
        XCTAssertEqual(panels.dock(of: .source), .innerLeft)
    }
}
