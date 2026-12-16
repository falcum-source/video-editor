import XCTest

extension XCUIApplication {
    /// The tool grid is lazy. Colour presets and resets can leave the inspector scrolled
    /// past the grid, especially when the controls share a shallow landscape panel.
    @MainActor
    func revealClipActions(file: StaticString = #filePath, line: UInt = #line) {
        let inspector = scrollViews["editor.clipInspector"].firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), file: file, line: line)
        let settings = buttons["Clip settings"].firstMatch
        for _ in 0..<8 where !settings.isHittable { inspector.swipeDown() }
        for _ in 0..<4 where !settings.isHittable { inspector.swipeUp() }
        XCTAssertTrue(settings.waitForHittable(), file: file, line: line)
        if !settings.isSelected { settings.tap() }
    }

    @MainActor
    func trimCommand(_ title: String) -> XCUIElement {
        // UIKit includes UIAction.subtitle in the spoken name on some iOS releases.
        descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@ AND (elementType == %d OR elementType == %d)", title,
            Int(XCUIElement.ElementType.button.rawValue), Int(XCUIElement.ElementType.menuItem.rawValue)
        )).firstMatch
    }
}
