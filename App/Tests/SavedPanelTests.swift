import XCTest
@testable import Editor

final class SavedPanelTests: XCTestCase {
    func testReopenAppliedWorkspacesAndClosedToolsAtDifferentWindowSizes() throws {
        let reader = SavedPanelReader()
        for preset in WorkspacePreset.allCases {
            var expected = preset.layout
            if preset == .wide {
                expected.panels?.closeTool(.captions)
                expected.panels?.closeTool(.source)
                expected.panels?.reveal(.mixer)
            }
            let data = try expected.panels.map { try JSONEncoder().encode($0) } ?? Data()
            let snapshot = reader.read(data)
            let recovered = WorkspaceConfiguration(
                panels: snapshot.custom, tab: .restored(expected.tab.rawValue, from: snapshot),
                separate: snapshot.landscapeSplit(requested: expected.separate),
                monitorPercent: WorkspaceConfiguration.restoredMonitor(expected.monitorPercent),
                browserPercent: WorkspaceConfiguration.restoredBrowser(expected.browserPercent)
            )
            XCTAssertEqual(recovered, expected)
            for size in [CGSize(width: 1280, height: 916), CGSize(width: 600, height: 890),
                         CGSize(width: 720, height: 472), CGSize(width: 1024, height: 680)] {
                guard WorkspaceViewport(size: size, phone: false, pad: true) == .desktop else {
                    XCTAssertEqual(reader.read(data).custom, expected.panels)
                    continue
                }
                let tiles = recovered.tiles(in: size)
                for tile in tiles {
                    XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01).contains(tile.rect))
                    XCTAssertGreaterThanOrEqual(tile.rect.width, 132)
                }
                if preset == .wide {
                    XCTAssertTrue(tiles.contains { $0.pane == .mixer })
                    XCTAssertTrue(tiles.contains { $0.pane == .transcript })
                    XCTAssertNil(recovered.panels?.dock(of: .source))
                    XCTAssertNil(recovered.panels?.dock(of: .captions))
                }
            }
        }
    }

    func testInvalidPreferencesRecoverIndependentlyBeforeLayingOutDividers() {
        let reader = SavedPanelReader()
        let standard = reader.read(Data())
        XCTAssertEqual(WorkspaceSelection.restored(nil, from: standard), .project)
        XCTAssertEqual(WorkspaceSelection.restored("Missing", from: standard), .project)
        XCTAssertEqual(WorkspaceSelection.restored("Effects", from: reader.read(Data([0]))), .project)
        for invalid in [Int.min, -1, 0, 35, 61, 110, Int.max] {
            XCTAssertEqual(WorkspaceConfiguration.restoredMonitor(invalid), 50)
            XCTAssertEqual(WorkspaceConfiguration.restoredBrowser(invalid), 42)
        }
        for value in 40...60 { XCTAssertEqual(WorkspaceConfiguration.restoredMonitor(value), value) }
        for value in 36...48 { XCTAssertEqual(WorkspaceConfiguration.restoredBrowser(value), value) }
    }

    func testInvalidLayoutsDoNotEnableThirdColumnOrReusePreviousDock() throws {
        let reader = SavedPanelReader()
        let valid = try JSONEncoder().encode(PanelArrangement())
        for malformed in [
            "invalid",
            #"{"groups":[],"selected":[]}"#,
            #"{"groups":["Left",["Project","Effects","Effect Controls","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[]}"#,
            #"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[],"stackingOrder":[]}"#
        ] {
            XCTAssertNotNil(reader.read(valid).custom)
            let data = Data(malformed.utf8)
            for _ in 0..<2 {
                let fallback = reader.read(data)
                XCTAssertTrue(fallback.corrupt)
                XCTAssertNil(fallback.custom)
                XCTAssertFalse(fallback.landscapeSplit(requested: true))
            }
            let standard = reader.read(Data())
            XCTAssertNil(standard.custom)
            XCTAssertFalse(standard.corrupt)
            XCTAssertTrue(standard.landscapeSplit(requested: true))
        }
    }

    func testActivePanelCanFloatFromTheLeftMenuAndDockAfterRelaunch() throws {
        let reader = SavedPanelReader()
        let layout = PanelLayout(size: CGSize(width: 1376, height: 944), rowFraction: 0.5,
                                 sideFraction: 0.25, timelineFirst: false)
        for pane in [EditorPane.project, .controls] {
            var panels = PanelArrangement()
            let cache = PanelMenuCache()
            if pane == .controls {
                panels.move(.controls, to: .left)
                panels.reveal(.effects)
                _ = cache.plans(for: .effects, layout: layout, panels: panels)
            }
            panels.reveal(pane)
            XCTAssertEqual(panels.active(.left), pane)
            let menu = cache.plans(for: pane, layout: layout, panels: panels)
            for other in EditorPane.allCases where panels.isVisible(other) {
                _ = cache.plans(for: other, layout: layout, panels: panels)
            }
            XCTAssertTrue(cache.isCurrent(menu, for: pane, panels: panels))
            panels.float(pane)
            let data = try JSONEncoder().encode(panels)
            var restored = try XCTUnwrap(reader.read(data).custom)
            XCTAssertEqual(restored.windows, [pane])
            XCTAssertFalse(cache.isCurrent(menu, for: pane, panels: restored))
            XCTAssertTrue(restored.acceptsWindowAction(pane, from: panels))
            XCTAssertTrue(CGRect(origin: .zero, size: layout.size).contains(restored.frame(for: pane, in: layout.size)))
            restored.dock(pane)
            XCTAssertTrue(restored.windows.isEmpty)
            XCTAssertEqual(restored.active(.left), pane)
            XCTAssertTrue(restored.containsEachPanelOnce)
        }
    }

    func testReopenCustomTabsAndFloatingPanels() throws {
        let reader = SavedPanelReader()
        var custom = PanelArrangement()
        custom.move(.controls, to: .left)
        custom.reveal(.effects)
        XCTAssertEqual(reader.read(try JSONEncoder().encode(custom)).custom, custom)
        custom.float(.controls)
        custom.float(.sequence)
        custom.place(.sequence, frame: CGRect(x: 40, y: 30, width: 500, height: 400))
        XCTAssertEqual(reader.read(try JSONEncoder().encode(custom)).custom, custom)
        let old = #"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[],"returnDock":"Right"}"#
        let legacy = try XCTUnwrap(reader.read(Data(old.utf8)).custom)
        XCTAssertEqual(legacy.windows, [.controls])
    }
}
