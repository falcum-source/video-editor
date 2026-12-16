import XCTest
@testable import Editor

final class WorkspacePresetTests: XCTestCase {
    private let sizes = [
        CGSize(width: 720, height: 330), CGSize(width: 744, height: 540),
        CGSize(width: 1024, height: 700), CGSize(width: 1194, height: 720),
        CGSize(width: 1366, height: 930)
    ]

    func testCompactAndDesktopTabsHaveOneSelectionAcrossRotation() {
        let choices: [WorkspaceSelection] = [.project, .timeline, .effects, .controls]
        XCTAssertEqual(choices.map(\.pane), [.project, .sequence, .effects, .controls])
        for current in choices {
            for first in [WorkspaceSelection.project, .timeline] {
                for separate in [true, false] {
                    let tabs: [WorkspaceSelection] = separate ? [first, .effects] : [first, .effects, .controls]
                    let active = tabs.filter { $0.isSelected(for: current, separateInspector: separate) }
                    switch current {
                    case .project, .timeline: XCTAssertEqual(active, [first])
                    case .effects: XCTAssertEqual(active, [.effects])
                    case .controls: XCTAssertEqual(active, [separate ? .effects : .controls])
                    }
                }
            }
        }
    }

    func testFocusReservesCloseOnlyWhenEveryTabStillFits() throws {
        let saved = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        for width in 132...440 {
            for label: CGFloat in [72, 96, 132] {
                var panels = saved
                let space = CGFloat(width)
                let slot = panels.hasCloseSlot(.innerLeft, width: space, labelWidth: label)
                XCTAssertEqual(slot, space >= 88 + 2 * label)
                let original = panels.visibleTabs(.innerLeft, width: space)
                if slot { XCTAssertEqual(panels.visibleTabs(.innerLeft, width: space - 44), original) }
                panels.reveal(.source)
                XCTAssertEqual(panels.hasCloseSlot(.innerLeft, width: space, labelWidth: label), slot)
                XCTAssertEqual(panels.visibleTabs(.innerLeft, width: space), original)
                XCTAssertEqual(panels.focus(after: saved, current: .controls), .source)
                XCTAssertFalse(panels.hasCloseSlot(.centre, width: space, labelWidth: label))
            }
        }
    }

    func testCloseDoesNotArmSiblingAndLateFloatingActionsCannotReopenTools() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        panels.float(.source)
        panels.float(.colour)
        let snapshot = panels
        panels.reveal(.source)
        XCTAssertTrue(panels.acceptsWindowAction(.source, from: snapshot))
        panels.closeTool(.source)
        XCTAssertFalse(panels.acceptsWindowAction(.source, from: snapshot))
        XCTAssertFalse(panels.acceptsWindowAction(.colour, from: snapshot))
        XCTAssertNil(panels.focus(after: snapshot, current: .source))
        panels.showTool(.source)
        XCTAssertTrue(panels.isVisible(.source))
        XCTAssertFalse(panels.acceptsWindowAction(.source, from: snapshot))
        let reopened = panels
        panels.closeTool(.source)
        XCTAssertTrue(panels.isVisible(.controls))
        XCTAssertNil(panels.focus(after: reopened, current: .source))
    }

    func testMenuPlansMatchDragDestinationsAndReuseEveryMountedHeader() {
        let cache = PanelMenuCache()
        for preset in WorkspacePreset.allCases {
            let panels = preset.layout.arrangement(separate: preset.layout.separate)
            let visible = PanelDock.allCases.compactMap { panels.active($0) }
            for size in sizes {
                let layout = PanelLayout(size: size, rowFraction: 0.6, sideFraction: 0.25, timelineFirst: false)
                let first = visible.map { cache.plans(for: $0, layout: layout, panels: panels) }
                for (pane, menu) in zip(visible, first) {
                    XCTAssertTrue(cache.plans(for: pane, layout: layout, panels: panels) === menu)
                    XCTAssertTrue(cache.isCurrent(menu, for: pane, panels: panels))
                    let drag = layout.dropMap(pane, in: panels, standardWidth: nil)
                    XCTAssertEqual(menu.insertions.map(\.label), drag.insertions.map(\.label))
                    XCTAssertEqual(menu.insertions.map(\.result), drag.insertions.map(\.result))
                    let stacks = panels.columns.compactMap { top -> PanelArrangement? in
                        var next = panels
                        guard next.stack(pane, below: top) != nil, next.active(top) != nil else { return nil }
                        return next
                    }
                    XCTAssertEqual(menu.stacks.map(\.result), stacks)
                }
            }
        }
    }

    func testOpenPanelMenuCannotReplaceNewerTabsWindowPositionsOrResize() throws {
        let cache = PanelMenuCache()
        let original = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        let layout = PanelLayout(size: sizes[2], rowFraction: 0.6, sideFraction: 0.25, timelineFirst: false)
        let open = cache.plans(for: .project, layout: layout, panels: original)
        XCTAssertFalse(open.insertions.isEmpty)
        var panels = original
        panels.reveal(.transcript)
        // The binding may change before SwiftUI has redrawn another header.
        XCTAssertFalse(cache.isCurrent(open, for: .project, panels: panels))
        _ = cache.plans(for: .program, layout: layout, panels: panels)
        let reopened = cache.plans(for: .project, layout: layout, panels: original)
        XCTAssertFalse(cache.isCurrent(open, for: .project, panels: original))
        XCTAssertTrue(cache.isCurrent(reopened, for: .project, panels: original))
        panels = original
        panels.setStackPercent(37, for: .right)
        XCTAssertFalse(cache.isCurrent(reopened, for: .project, panels: panels))
        panels.float(.controls)
        let floating = cache.plans(for: .project, layout: layout, panels: panels)
        panels.place(.controls, frame: CGRect(x: 120, y: 42, width: 320, height: 400))
        XCTAssertFalse(cache.isCurrent(floating, for: .project, panels: panels))
        let tall = cache.plans(for: .project, layout: layout, panels: original)
        let small = PanelLayout(size: sizes[0], rowFraction: 0.6, sideFraction: 0.25, timelineFirst: false)
        let resized = cache.plans(for: .project, layout: small, panels: original)
        XCTAssertFalse(cache.isCurrent(tall, for: .project, panels: original))
        XCTAssertFalse(resized.insertions.contains { $0.label == "Insert middle row" })
    }

    func testWideToolsShareColumnsAndNeverMoveProgramOnTabChanges() throws {
        let wide = WorkspacePreset.wide.layout
        let original = try XCTUnwrap(wide.panels)
        XCTAssertTrue(wide.isValid)
        XCTAssertTrue(original.windows.isEmpty)
        XCTAssertEqual(original.columns, [.left, .innerLeft, .centre, .right])
        XCTAssertEqual(original.column(.right), [.right, .lower])
        XCTAssertEqual(original.groups[.lower], [.captions, .transcript])
        XCTAssertEqual(original.groups[.right], [.colour, .mixer])
        XCTAssertEqual(original.groups[.innerLeft], [.controls, .source])
        XCTAssertTrue(original.isVisible(.controls))
        for size in sizes + [CGSize(width: 1920, height: 980)] {
            var panels = original
            let canvas = PanelLayout(size: size, rowFraction: 0.6, sideFraction: 40.0 / 168, timelineFirst: false)
            let first = canvas.frames(panels)
            let program = try XCTUnwrap(first[.centre])
            let source = try XCTUnwrap(first[.innerLeft])
            XCTAssertGreaterThanOrEqual(source.width, 3 * 44)
            XCTAssertEqual(original.visibleTabs(.innerLeft, width: source.width), [.controls, .source])
            let grading = try XCTUnwrap(first[.right])
            let captions = try XCTUnwrap(first[.lower])
            XCTAssertGreaterThanOrEqual(program.width, 286 - 0.01)
            XCTAssertGreaterThanOrEqual(grading.width, 3 * 44)
            XCTAssertGreaterThanOrEqual(captions.height, 89 - 0.01)
            XCTAssertEqual(grading.minX, program.maxX + 3, accuracy: 0.01)
            XCTAssertEqual(grading.maxX, size.width, accuracy: 0.01)
            XCTAssertEqual(captions.minY, grading.maxY + 3, accuracy: 0.01)
            XCTAssertEqual(captions.maxY, program.maxY, accuracy: 0.01)
            for pane in [EditorPane.mixer, .transcript, .effects, .colour, .captions, .source, .controls] {
                panels.reveal(pane)
                XCTAssertTrue(panels.isVisible(pane))
                XCTAssertEqual(canvas.frames(panels), first)
            }
            for percent in stride(from: 30, through: 70, by: 2) {
                panels.setStackPercent(percent, for: .right)
                let frames = canvas.frames(panels)
                for (dock, rect) in first where dock != .right && dock != .lower {
                    XCTAssertEqual(frames[dock], rect)
                }
                panels.setStackPercent(100 - percent, for: .left)
                let moved = canvas.frames(panels)
                XCTAssertEqual(moved[.right], frames[.right])
                XCTAssertEqual(moved[.lower], frames[.lower])
                XCTAssertEqual(moved[.centre], first[.centre])
                panels.setStackPercent(original.stackPercent(.left), for: .left)
            }
        }
    }

    func testOptionalPanelsNeverAppearInOldWorkspacesAndReturnToSiblingTabs() throws {
        let data = Data(#"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Right",["Effect Controls"],"Bottom",["Sequence"]],"selected":[]}"#.utf8)
        let legacy = try XCTUnwrap(SavedPanelReader().read(data).custom)
        XCTAssertFalse(legacy.hasTools)
        XCTAssertTrue(legacy.windows.isEmpty)
        XCTAssertFalse(legacy.destinations.contains(.lower))
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        XCTAssertNil(legacy.dock(of: .source))
        panels.closeTool(.source)
        panels.showTool(.source)
        XCTAssertEqual(panels.dock(of: .source), panels.dock(of: .controls))
        XCTAssertTrue(panels.isVisible(.source))
        panels.closeTool(.source)
        XCTAssertTrue(panels.isVisible(.controls))
        panels.closeTool(.program)
        XCTAssertTrue(panels.isVisible(.program))
        panels.closeTool(.captions)
        XCTAssertTrue(panels.isVisible(.transcript))
        panels.showTool(.captions)
        XCTAssertTrue(panels.isVisible(.captions))
        XCTAssertEqual(panels.dock(of: .captions), .lower)
        panels.float(.colour)
        panels.float(.captions)
        panels.showTool(.colour)
        XCTAssertEqual(panels.windows, [.captions, .colour])
        panels.closeTool(.captions)
        panels.closeTool(.colour)
        XCTAssertTrue(panels.windows.isEmpty)
        panels.closeTool(.mixer)
        XCTAssertEqual(panels.dock(of: .transcript), .right)
        XCTAssertFalse(panels.destinations.contains(.lower))
        panels.closeTool(.transcript)
        XCTAssertFalse(panels.hasTools)
        XCTAssertTrue(panels.containsEachPanelOnce)
        XCTAssertEqual(SavedPanelReader().read(try JSONEncoder().encode(panels)).custom, panels)
    }

    func testNarrowTabGroupsProtectTheirMenuAndCurrentSelection() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        for pane in EditorPane.allCases { panels.move(pane, to: .left) }
        for pane in EditorPane.allCases {
            panels.reveal(pane)
            for width in [88, 132, 160, 219, 220, 320, 420, 470] {
                let tabs = panels.visibleTabs(.left, width: CGFloat(width))
                XCTAssertTrue(tabs.contains(pane))
                XCTAssertEqual(Set(tabs).count, tabs.count)
                XCTAssertEqual(tabs.count, min(EditorPane.allCases.count, width / 44 - 1))
            }
        }
    }

    func testSwitchingBackToNeighbourDoesNotDisplaceTheOverflowTab() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        for pane in EditorPane.allCases { panels.move(pane, to: .left) }
        let all = try XCTUnwrap(panels.groups[.left])
        for width: CGFloat in [88, 141, 168, 208, 220, 286, 330, 484] {
            for pane in all {
                panels.reveal(pane)
                let visible = panels.visibleTabs(.left, width: width)
                for adjacent in visible {
                    panels.reveal(adjacent)
                    XCTAssertEqual(panels.visibleTabs(.left, width: width, keeping: visible.last), visible)
                }
                for hidden in all where !visible.contains(hidden) {
                    panels.reveal(hidden)
                    let next = panels.visibleTabs(.left, width: width, keeping: visible.last)
                    XCTAssertEqual(next, Array(visible.dropLast()) + [hidden])
                }
            }
        }
        let removed = try XCTUnwrap(all.last)
        panels.move(removed, to: .right)
        let current = panels.visibleTabs(.left, width: 141, keeping: removed)
        XCTAssertFalse(current.contains(removed))
        XCTAssertEqual(Set(current).count, 2)
    }

    func testWideDragNeverDiscardsTabsWhenAllSixSlotsAreInUse() throws {
        let panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        for pane in EditorPane.allCases {
            for boundary in 0...panels.columns.count {
                var next = panels
                if next.insertColumn(pane, at: boundary) == nil { XCTAssertEqual(next, panels) }
                XCTAssertTrue(next.containsEachPanelOnce)
                XCTAssertEqual(Set(next.groups.values.flatMap { $0 }), Set(EditorPane.allCases))
            }
        }
        let orphan = Data(#"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Right",["Effect Controls"],"Bottom",["Sequence"],"Lower pane",["Captions"]],"selected":[]}"#.utf8)
        XCTAssertTrue(SavedPanelReader().read(orphan).corrupt)
    }

    func testStudioKeepsTheBrowserStackBesideControlsAndProgram() throws {
        for size in sizes {
            let layout = WorkspacePreset.studio.layout
            let tiles = Dictionary(uniqueKeysWithValues: layout.tiles(in: size).map { ($0.pane, $0.rect) })
            let project = try XCTUnwrap(tiles[.project])
            let effects = try XCTUnwrap(tiles[.effects])
            let controls = try XCTUnwrap(tiles[.controls])
            let program = try XCTUnwrap(tiles[.program])
            let timeline = try XCTUnwrap(tiles[.sequence])
            XCTAssertEqual(project.maxY + 3, effects.minY, accuracy: 0.001)
            XCTAssertEqual(project.width, effects.width)
            XCTAssertEqual(effects.maxX + 3, controls.minX, accuracy: 0.001)
            XCTAssertEqual(effects.maxY, controls.maxY, accuracy: 0.001)
            XCTAssertEqual(controls.maxX + 3, program.minX, accuracy: 0.001)
            XCTAssertEqual(controls.maxY, program.maxY)
            XCTAssertEqual(program.maxY + 3, timeline.minY, accuracy: 0.001)
            XCTAssertEqual(timeline.maxX, size.width)
            XCTAssertGreaterThanOrEqual(program.width, 286)
        }
    }

    func testStudioShrinksContinuouslyAndProtectsBothHalvesOfTheStack() throws {
        for threeRows in [false, true] {
            var panels = try XCTUnwrap(WorkspacePreset.studio.layout.panels)
            if threeRows { panels.move(.controls, to: .middle) }
            let effects = try XCTUnwrap(panels.dock(of: .effects))
            for first in [false, true] {
                var previous = [PanelDock: CGRect]()
                for height in 0...720 {
                    let canvas = PanelLayout(size: CGSize(width: 720, height: height),
                                             rowFraction: 0.58, sideFraction: 40.0 / 168, timelineFirst: first)
                    let frames = canvas.frames(panels)
                    for (dock, rect) in frames {
                        XCTAssertGreaterThanOrEqual(rect.minY, -0.001)
                        XCTAssertLessThanOrEqual(rect.maxY, CGFloat(height) + 0.001)
                        for (other, frame) in frames where other != dock {
                            XCTAssertTrue(frame.intersection(rect).isEmpty)
                        }
                        if let old = previous[dock] {
                            XCTAssertEqual(old.minY, rect.minY, accuracy: 1.001)
                            XCTAssertEqual(old.maxY, rect.maxY, accuracy: 1.001)
                        }
                    }
                    // Every pane has room for a header and a 44 pt target once
                    // the window fits all three (or four) vertically aligned panes.
                    if height >= (threeRows ? 365 : 273) {
                        for dock in [PanelDock.left, effects, .bottom] {
                            XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames[dock]).height, 89)
                        }
                    }
                    if !threeRows && height == 330 {
                        XCTAssertEqual(frames[.bottom]?.height, 146)
                    }
                    if !threeRows && height == 720 {
                        XCTAssertEqual(try XCTUnwrap(frames[.centre]).height, 720 * 0.58, accuracy: 0.001)
                    }
                    previous = frames
                }
            }
        }
    }

    func testResizeStackWithoutMovingNeighbouringPanelsOrTimeline() throws {
        let config = WorkspacePreset.studio.layout
        for size in sizes {
            for first in [false, true] {
                var panels = try XCTUnwrap(config.panels)
                let canvas = PanelLayout(size: size, rowFraction: 0.58, sideFraction: 40.0 / 168, timelineFirst: first)
                let initial = canvas.frames(panels)
                let lower = try XCTUnwrap(panels.dock(of: .effects))
                let row = PanelSplit(direction: .rows, layout: canvas, panels: panels)
                let rowGrip = try XCTUnwrap(row.grip(58))
                let timeline = try XCTUnwrap(initial[.bottom])
                XCTAssertEqual(rowGrip.y, first ? timeline.maxY + 1.5 : timeline.minY - 1.5, accuracy: 0.001)
                let grip = PanelSplit(direction: .stack(.left), layout: canvas, panels: panels)
                if let origin = grip.origin {
                    let end = PanelSplit.Drag(grip, from: origin).destination(CGSize(width: 0, height: -160))
                    panels.setStackPercent(end.percent, for: .left)
                    let result = canvas.frames(panels)
                    XCTAssertEqual(end.point.y, try XCTUnwrap(result[lower]).minY - 1.5, accuracy: 0.001)
                    XCTAssertLessThan(end.percent, 52)
                    for dock in [PanelDock.innerLeft, .centre, .bottom] { XCTAssertEqual(result[dock], initial[dock]) }
                }
                panels.setStackPercent(120, for: .left)
                XCTAssertEqual(panels.stackPercent(.left), 70)
                panels.setStackPercent(-10, for: .left)
                XCTAssertEqual(panels.stackPercent(.left), 30)
            }
        }
    }

    func testFloatingEitherHalfPreservesItsColumnAndDockRestoresTheSplit() throws {
        for pane in [EditorPane.project, .effects] {
            var panels = try XCTUnwrap(WorkspacePreset.studio.layout.panels)
            let other: EditorPane = pane == .project ? .effects : .project
            panels.setStackPercent(42, for: .left)
            let canvas = PanelLayout(size: sizes[3], rowFraction: 0.58, sideFraction: 0.24, timelineFirst: false)
            let original = canvas.frames(panels)
            let column = canvas.columnFrame(.left, in: panels, frames: original)
            panels.float(pane)
            XCTAssertEqual(panels.active(.left), other)
            XCTAssertEqual(canvas.frames(panels)[.left], column)
            let data = try JSONEncoder().encode(panels)
            panels = try XCTUnwrap(SavedPanelReader().read(data).custom)
            panels.dock(pane)
            XCTAssertTrue(panels.windows.isEmpty)
            XCTAssertEqual(canvas.frames(panels), original)
            XCTAssertEqual(panels.active(.left), .project)
            panels.float(pane)
            panels.move(.controls, to: .left)
            panels.dock(pane)
            XCTAssertTrue(panels.containsEachPanelOnce)
            XCTAssertEqual(panels.dock(of: .controls), .left)
        }
    }

    func testDockAfterColumnInsertFollowsTheOtherHalfAcrossSavedLayouts() throws {
        for preset in [WorkspacePreset.studio, .wide] {
            for pane in [EditorPane.project, .effects] {
                var panels = try XCTUnwrap(preset.layout.panels)
                panels.setStackPercent(41, for: .left)
                panels.float(pane)
                let inserted: EditorPane = preset == .wide ? .source : .sequence
                XCTAssertNotNil(panels.insertColumn(inserted, at: 0))
                let columns = panels.columns
                let data = try JSONEncoder().encode(panels)
                panels = try XCTUnwrap(SavedPanelReader().read(data).custom)
                panels.dock(pane)
                XCTAssertEqual(panels.columns, columns)
                XCTAssertTrue(panels.isVisible(.program))
                XCTAssertTrue(panels.isVisible(inserted))
                XCTAssertTrue(panels.containsEachPanelOnce)
                let project = try XCTUnwrap(panels.dock(of: .project))
                let effects = try XCTUnwrap(panels.dock(of: .effects))
                if preset == .wide {
                    // Five columns plus the text stack leave no free vertical slot.
                    XCTAssertEqual(effects, project)
                    XCTAssertEqual(panels.active(project), pane)
                } else {
                    XCTAssertEqual(panels.column(project), [project, effects])
                    XCTAssertEqual(panels.stackPercent(project), 41)
                }
            }
        }
    }

    func testDockKeepsReplacementPanelInItsOwnSlot() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        panels.float(.effects)
        let replacement = try XCTUnwrap(panels.stack(.source, below: .left))
        panels.setStackPercent(67, for: .left)
        panels.dock(.effects)
        XCTAssertEqual(panels.column(.left), [.left, replacement])
        XCTAssertEqual(panels.stackPercent(.left), 67)
        XCTAssertEqual(panels.groups[replacement], [.source])
        XCTAssertEqual(panels.active(.left), .effects)
        XCTAssertTrue(panels.containsEachPanelOnce)
    }

    func testRememberTabsWindowsAndNamesWithoutSilentlyOverwriting() throws {
        var config = WorkspacePreset.studio.layout
        config.panels?.setStackPercent(64, for: .left)
        config.panels?.float(.controls)
        config.panels?.place(.controls, frame: CGRect(x: 630, y: 180, width: 280, height: 320))
        var saved = WorkspaceCollection()
        try saved.save(config, name: "  Main   cut\n")
        let first = try XCTUnwrap(saved.entries.first)
        XCTAssertEqual(first.name, "Main cut")
        let data = try saved.data()
        XCTAssertEqual(WorkspaceCollection(data: data), saved)
        for name in ["MAIN Cut", " ", "studio", String(repeating: "x", count: 41)] {
            XCTAssertThrowsError(try saved.save(WorkspacePreset.review.layout, name: name))
        }
        XCTAssertEqual(saved.entries, [first])
        try saved.save(WorkspacePreset.review.layout, name: "Second cut", replacing: first)
        XCTAssertEqual(saved.entries.first?.id, first.id)
        XCTAssertThrowsError(try saved.remove(first))
        XCTAssertThrowsError(try saved.save(config, name: "Stale edit", replacing: first))
        try saved.remove(XCTUnwrap(saved.entries.first))
        XCTAssertEqual(saved, WorkspaceCollection())
        XCTAssertNil(WorkspaceCollection(data: Data("x".utf8)))
        XCTAssertNil(WorkspaceCollection(data: try JSONEncoder().encode([first, first])))
        config.monitorPercent = .max
        XCTAssertThrowsError(try saved.save(config, name: "Broken"))
    }

    func testRejectMissingOrCyclicStackReferences() {
        let groups = #""groups":["Left",["Project","Effects"],"Centre",["Program"],"Right",["Effect Controls"],"Bottom",["Sequence"]],"selected":[]"#
        let reader = SavedPanelReader()
        for pair in [
            #""lowerDocks":["Left","Left"]"#, #""lowerDocks":["Centre","Bottom"]"#,
            #""lowerDocks":["Left","Centre","Centre","Left"]"#, #""lowerDocks":["Left","Inner left"]"#,
            #""stackPercents":["Right",50]"#, #""lowerDocks":["Left","Right"],"stackPercents":["Left",29]"#
        ] {
            let data = Data(("{"+groups+","+pair+"}").utf8)
            XCTAssertTrue(reader.read(data).corrupt)
        }
    }

    func testRepeatedStacksMovesDragsAndRestoresKeepEveryPanelReachable() throws {
        var panels = try XCTUnwrap(WorkspacePreset.studio.layout.panels)
        let reader = SavedPanelReader()
        var seed: UInt64 = 123456
        func pick<T>(_ options: [T]) -> T {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return options[Int((seed >> 32) % UInt64(options.count))]
        }
        for step in 0..<1500 {
            let pane = pick(EditorPane.allCases)
            switch pick(Array(0..<10)) {
            case 0, 1: panels.stack(pane, below: pick(PanelDock.columns))
            case 2: panels.float(pane)
            case 3: panels.dock(pane)
            case 4: _ = panels.insertColumn(pane, at: pick(Array(0...panels.columns.count)))
            case 5: panels.reveal(pane)
            case 6: panels.closeTool(pane)
            case 7: panels.showTool(pane)
            default: panels.move(pane, to: pick(PanelDock.allCases), swap: pick([true, false]))
            }
            guard panels.containsEachPanelOnce else { return XCTFail("Missing panel after move \(step)") }
            if step.isMultiple(of: 10) {
                XCTAssertEqual(reader.read(try JSONEncoder().encode(panels)).custom, panels)
            }
            let canvas = PanelLayout(size: pick(sizes), rowFraction: 0.55, sideFraction: 0.25, timelineFirst: step % 2 == 0)
            let rects = canvas.frames(panels)
            for dock in PanelDock.allCases where panels.active(dock) != nil {
                let frame = try XCTUnwrap(rects[dock])
                XCTAssertGreaterThan(frame.height, 0)
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.01)
                XCTAssertGreaterThanOrEqual(frame.minY, -0.01)
                XCTAssertLessThanOrEqual(frame.maxX, canvas.size.width + 0.01)
                XCTAssertLessThanOrEqual(frame.maxY, canvas.size.height + 0.01)
                for (other, rect) in rects where other != dock { XCTAssertFalse(frame.intersects(rect)) }
            }
        }
    }

    func testStageManagerResizeReusesOnlyGeometryIndependentMenuPlans() throws {
        for preset in WorkspacePreset.allCases {
            let panels = preset.layout.arrangement(separate: preset.layout.separate)
            let cache = PanelMenuCache()
            let panes = PanelDock.allCases.compactMap { panels.active($0) }
            for tall in [true, false] {
                var plans: [EditorPane: PanelMenuCache.Plans] = [:]
                for (width, fraction) in [(720, 0.40), (1024, 0.50), (1280, 0.60)] {
                    for first in [true, false] {
                        let size = CGSize(width: width, height: (tall ? 540 : 330) + (width - 720) / 3)
                        let layout = PanelLayout(size: size, rowFraction: fraction, sideFraction: 0.23, timelineFirst: first)
                        for pane in panes {
                            let options = cache.plans(for: pane, layout: layout, panels: panels)
                            if let previous = plans[pane] { XCTAssertTrue(previous === options) }
                            plans[pane] = options
                            let fresh = layout.insertions(pane, in: panels)
                            XCTAssertEqual(fresh.map(\.label), options.insertions.map(\.label))
                            XCTAssertEqual(fresh.map(\.result), options.insertions.map(\.result))
                        }
                    }
                }
            }
        }
    }

    func testStackedHeaderEdgesAlwaysGroupEvenOverColumnInsertionStrips() throws {
        for preset in [WorkspacePreset.studio, .wide] {
            let original = try XCTUnwrap(preset.layout.panels)
            let data = try JSONEncoder().encode(original)
            let panels = try XCTUnwrap(SavedPanelReader().read(data).custom)
            for first in [false, true] {
                for size in sizes {
                    let layout = PanelLayout(size: size, rowFraction: 0.6, sideFraction: 0.24, timelineFirst: first)
                    let dock = try XCTUnwrap(panels.dock(of: .effects))
                    let effects = try XCTUnwrap(layout.frames(panels)[dock])
                    let pane: EditorPane = preset == .wide ? .source : .controls
                    let map = layout.dropMap(pane, in: panels, standardWidth: nil)
                    let own = layout.dropMap(.effects, in: panels, standardWidth: nil)
                    for x in [effects.minX + 1, effects.minX + 22, effects.midX, effects.maxX - 1] {
                        for y in [effects.minY, effects.minY + 22, effects.minY + 43] {
                            let point = CGPoint(x: x, y: y)
                            let drop = try XCTUnwrap(map.landing(at: point))
                            XCTAssertEqual(drop.label, "Group with Effects")
                            XCTAssertEqual(drop.result.dock(of: pane), drop.result.dock(of: .effects))
                            XCTAssertNil(own.landing(at: point))
                        }
                    }
                }
            }
        }
    }
}
