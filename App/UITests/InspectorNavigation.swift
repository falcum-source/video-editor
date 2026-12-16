import XCTest

extension XCUIApplication {
    /// The tool grid is lazy. Colour presets and resets can leave the inspector scrolled
    /// past the grid, especially when the controls share a shallow landscape panel.
    @MainActor
    func revealClipActions(file: StaticString = #filePath, line: UInt = #line) {
        let inspector = scrollViews["editor.clipInspector"].firstMatch
        guard inspector.appears(within: 5) else {
            return XCTFail("Clip inspector did not open", file: file, line: line)
        }
        let settings = buttons["Clip settings"].firstMatch
        for attempt in 0..<12 {
            if settings.exists && settings.isHittable { break }
            if attempt < 8 { inspector.swipeDown() }
            else { inspector.swipeUp() }
        }
        guard settings.waitForHittable() else {
            return XCTFail("Cannot reach Clip settings. \(settings.debugDescription)", file: file, line: line)
        }
        if !settings.isSelected { settings.tap() }
    }

    @MainActor
    func trimCommand(_ title: String) -> XCUIElement {
        // UIKit can expose the row as a menu item, a button with its subtitle,
        // or a separate title. Never choose a similarly named toolbar action.
        let escaped = NSRegularExpression.escapedPattern(for: title)
        let pattern = "(?s)^" + escaped + "(?:$|[,.:\\n].*|\\s+(?:Trim|Move|Change|Hold|Includes)\\b.*)"
        return descendants(matching: .any).matching(NSPredicate(
            format: "(identifier == %@ OR label MATCHES %@) AND (elementType == %d OR elementType == %d OR elementType == %d)",
            title, pattern, Int(XCUIElement.ElementType.button.rawValue), Int(XCUIElement.ElementType.menuItem.rawValue),
            Int(XCUIElement.ElementType.staticText.rawValue)
        )).firstMatch
    }
}
