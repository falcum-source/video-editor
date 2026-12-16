import EditorCore
import Foundation
import XCTest
@testable import Editor

final class EffectPreviewGridTests: XCTestCase {
    func testNarrowTabletKeepsTwoOrThreeColumnsWithRoomToTap() {
        let minimum = EffectPreviewGrid.minimum
        for panel in stride(from: CGFloat(141), through: 245, by: 0.5) {
            let width = panel - 20
            let grid = EffectPreviewGrid(width: width, scaledMinimum: minimum, accessibility: false)
            XCTAssertEqual(grid.columns, panel < 198 ? 2 : 3)
            let gaps = CGFloat(grid.columns - 1) * EffectPreviewGrid.gap
            let imageWidth = (width - gaps) / CGFloat(grid.columns)
            XCTAssertGreaterThanOrEqual(imageWidth, 56)
            XCTAssertGreaterThanOrEqual(imageWidth * 9 / 16 + 3 + 11, 44)
        }
    }

    func testCatalogPreservesTheFirstTwoShortcutsAndFullActionNames() {
        let narrow = EffectPreviewGrid(width: 121, scaledMinimum: 56, accessibility: false)
        let regular = EffectPreviewGrid(width: 222, scaledMinimum: 56, accessibility: false)
        let wide = EffectPreviewGrid(width: 640, scaledMinimum: 56, accessibility: false)
        let kinds = EffectPreviewGrid.kinds
        XCTAssertEqual(Array(kinds.prefix(3)), [.motionBlur, .crop, .gaussianBlur])
        XCTAssertEqual(Set(kinds).count, kinds.count)
        XCTAssertEqual(Set(kinds + EffectKind.gaming), Set(EffectKind.allCases))
        XCTAssertEqual(narrow.caption(.gaussianBlur), "Gaussian")
        XCTAssertEqual(regular.caption(.gaussianBlur), "Gaussian blur")
        XCTAssertEqual(regular.caption(.directionalBlur), "Dir. blur")
        XCTAssertEqual(EffectPreviewGrid.title(.directionalBlur), "Directional blur")
        XCTAssertEqual(EffectPreviewGrid.title(.gaussianBlur), "Gaussian blur")
        XCTAssertEqual(wide.columns, 3)
        for kind in kinds { XCTAssertEqual(wide.caption(kind), EffectPreviewGrid.title(kind)) }
    }

    func testQuickCategoriesExposeAllEffectsWithoutUnsupportedOrDuplicateTiles() {
        let categories = EffectPreviewCategory.allCases.filter { $0 != .video && $0 != .all }
        let contents = categories.flatMap(\.kinds)
        XCTAssertEqual(contents.count, EffectKind.allCases.count)
        XCTAssertEqual(Set(contents), Set(EffectKind.allCases))
        XCTAssertEqual(EffectPreviewCategory.video.kinds, EffectPreviewGrid.kinds)
        XCTAssertEqual(EffectPreviewCategory.blur.kinds.first, .motionBlur)
        XCTAssertEqual(EffectPreviewCategory.keying.kinds, [.chromaKey, .removeBackground])
        let all = EffectPreviewCategory.all.kinds
        XCTAssertEqual(Set(all), Set(contents))
        XCTAssertEqual(all.first, .cameraShake)
        XCTAssertEqual(all.last, .zoomPunch)
    }

    func testNarrowCaptionsRetainFullAccessibleTitles() {
        let narrow = EffectPreviewGrid(width: 121, scaledMinimum: 56, accessibility: false)
        let large = EffectPreviewGrid(width: 121, scaledMinimum: 90, accessibility: true)
        XCTAssertEqual(narrow.caption(.removeBackground), "Remove BG")
        for kind in EffectPreviewCategory.all.kinds {
            XCTAssertEqual(large.caption(kind), EffectPreviewGrid.title(kind))
        }
    }

    func testAccessibilityUsesFullCaptionsAndFewerColumns() {
        for width: CGFloat in [121, 190, 222, 384, 640] {
            let grid = EffectPreviewGrid(width: width, scaledMinimum: 90, accessibility: true)
            XCTAssertEqual(grid.columns, width < 185 ? 1 : 2)
            for kind in EffectPreviewGrid.kinds { XCTAssertEqual(grid.caption(kind), EffectPreviewGrid.title(kind)) }
        }
    }

    func testResizeOnlyPublishesStyleAndColumnChanges() {
        var previous: EffectPreviewGrid?
        var changes = 0
        for width in stride(from: CGFloat(121), through: 225, by: 0.25) {
            let next = EffectPreviewGrid(width: width, scaledMinimum: 56, accessibility: false)
            if let previous, previous != next { changes += 1 }
            previous = next
        }
        XCTAssertEqual(changes, 4)
    }
}
