import XCTest
@testable import EditorCore

final class ActionTests: XCTestCase {
    func testIDsAreUniqueAndWellFormed() {
        var seen = Set<String>()
        for action in ActionSpec.all {
            XCTAssertTrue(seen.insert(action.id).inserted, "\(action.id) twice")
            XCTAssertTrue(action.id.hasPrefix(action.category.rawValue + ".") || action.category == .clip
                          && action.id.hasPrefix("clip."), "\(action.id) is not under \(action.category)")
            XCTAssertFalse(action.title.isEmpty, action.id)
            XCTAssertFalse(action.symbol.isEmpty, action.id)
            XCTAssertFalse(action.summary.isEmpty, action.id)
            XCTAssertNil(action.id.rangeOfCharacter(from: .whitespacesAndNewlines), action.id)
        }
        XCTAssertNotNil(ActionSpec.find("edit.split"))
        XCTAssertNil(ActionSpec.find("edit.nothing"))
    }

    func testFamiliesFollowTheirLists() {
        for preset in EffectPreset.builtIn { XCTAssertNotNil(ActionSpec.find("effects.preset.\(preset.id)")) }
        for kind in TransitionKind.allCases { XCTAssertNotNil(ActionSpec.find("transitions.\(kind.rawValue)")) }
        for ramp in SpeedRampPreset.allCases { XCTAssertNotNil(ActionSpec.find("speed.ramp.\(ramp.rawValue)")) }
        for fit in FitMode.allCases { XCTAssertNotNil(ActionSpec.find("clip.fit.\(fit.rawValue)")) }
        for layout in SplitLayout.allCases { XCTAssertNotNil(ActionSpec.find("clip.layout.\(layout.rawValue)")) }
        for corner in LayoutCorner.allCases { XCTAssertNotNil(ActionSpec.find("clip.pip.\(corner.rawValue)")) }
        XCTAssertNotNil(ActionSpec.find("clip.sceneEditDetection"))
        XCTAssertNotNil(ActionSpec.find("markers.addSceneMarkers"))
        XCTAssertNotNil(ActionSpec.find("clip.replaceWithMedia"))
        XCTAssertNotNil(ActionSpec.find("media.replaceEverywhere"))
        XCTAssertNotNil(ActionSpec.find("effects.preset.hitShake"))
        XCTAssertNotNil(ActionSpec.find("trim.rollLeft"))
        XCTAssertNotNil(ActionSpec.find("playback.shuttleForward"))
        XCTAssertNotNil(ActionSpec.find("marks.in"))
    }

    func testDefaultShortcutsHaveNoConflicts() {
        let map = ShortcutMap()
        XCTAssertTrue(map.conflicts.isEmpty, "\(map.conflicts)")
        var seen: [KeyShortcut: String] = [:]
        for action in ActionSpec.all {
            guard let shortcut = action.shortcut else { continue }
            XCTAssertTrue(shortcut.isValid, action.id)
            XCTAssertFalse(KeyShortcut.reserved.contains(shortcut), "\(action.id) uses \(shortcut), kept by the system")
            if let other = seen[shortcut] { XCTFail("\(shortcut) for both \(other) and \(action.id)") }
            seen[shortcut] = action.id
        }
    }

    func testPremiereLikeDefaults() {
        let map = ShortcutMap()
        XCTAssertEqual(map.action(for: KeyShortcut("j")), "playback.shuttleBackward")
        XCTAssertEqual(map.action(for: KeyShortcut("k")), "playback.stop")
        XCTAssertEqual(map.action(for: KeyShortcut("l")), "playback.shuttleForward")
        XCTAssertEqual(map.action(for: KeyShortcut("i")), "marks.in")
        XCTAssertEqual(map.action(for: KeyShortcut("o")), "marks.out")
        XCTAssertEqual(map.action(for: KeyShortcut("k", .command)), "edit.split")
        XCTAssertEqual(map.action(for: KeyShortcut("z", .command)), "edit.undo")
        XCTAssertEqual(map.action(for: KeyShortcut("Z", .command)), "edit.redo")   // capital: Shift
        XCTAssertEqual(map.action(for: KeyShortcut(.delete, .shift)), "edit.rippleDelete")
        XCTAssertEqual(map.action(for: KeyShortcut("+")), nil)                     // Shift and "=": not bound
        XCTAssertEqual(map.action(for: KeyShortcut("=")), "view.zoomIn")
        XCTAssertEqual(map.action(for: KeyShortcut(" ")), "playback.playPause")
        XCTAssertEqual(map.action(for: KeyShortcut(.upArrow)), "playback.previousEdit")
        XCTAssertEqual(KeyShortcut("z", [.command, .shift]).display, "⇧⌘Z")
        XCTAssertEqual(KeyShortcut(.leftArrow, .option).display, "⌥←")
    }

    func testSettingShortcutsChecksConflicts() throws {
        var map = ShortcutMap()
        // Taken by Mark In.
        XCTAssertThrowsError(try map.set(KeyShortcut("i"), for: "edit.razor")) { error in
            XCTAssertEqual(error as? ShortcutError, .conflict(["marks.in"]))
        }
        XCTAssertEqual(map.shortcut(for: "edit.razor"), KeyShortcut("c"))
        // Replacing takes it from Mark In.
        XCTAssertEqual(try map.set(KeyShortcut("i"), for: "edit.razor", replacing: true), ["marks.in"])
        XCTAssertEqual(map.shortcut(for: "edit.razor"), KeyShortcut("i"))
        XCTAssertNil(map.shortcut(for: "marks.in"))
        XCTAssertEqual(map.action(for: KeyShortcut("i")), "edit.razor")
        XCTAssertNil(map.action(for: KeyShortcut("c")))
        XCTAssertTrue(map.conflicts.isEmpty)

        XCTAssertThrowsError(try map.set(KeyShortcut("h", .command), for: "edit.razor")) {
            XCTAssertEqual($0 as? ShortcutError, .reserved)
        }
        XCTAssertThrowsError(try map.set(KeyShortcut("ab"), for: "edit.razor")) {
            XCTAssertEqual($0 as? ShortcutError, .invalidKey)
        }
        XCTAssertThrowsError(try map.set(KeyShortcut("y"), for: "edit.nothing")) {
            XCTAssertEqual($0 as? ShortcutError, .unknownAction("edit.nothing"))
        }

        // A shortcut for an action that had none, and removing one.
        try map.set(KeyShortcut("f", [.option, .shift]), for: "clip.freezeFrame")
        XCTAssertEqual(map.action(for: KeyShortcut("F", .option)), "clip.freezeFrame")
        try map.set(nil, for: "playback.stop")
        XCTAssertNil(map.action(for: KeyShortcut("k")))

        // Back to the defaults.
        map.reset("marks.in")
        XCTAssertEqual(map.shortcut(for: "marks.in"), KeyShortcut("i"))
        XCTAssertEqual(map.conflicts[KeyShortcut("i")], ["edit.razor", "marks.in"])
        XCTAssertEqual(map.action(for: KeyShortcut("i")), "edit.razor")   // the user's own choice wins
        map.resetAll()
        XCTAssertTrue(map.isDefault)
        XCTAssertEqual(map, ShortcutMap())
        // Setting a default again stores nothing.
        try map.set(KeyShortcut("c"), for: "edit.razor")
        XCTAssertTrue(map.isDefault)
    }

    func testShortcutMapSavesOnlyChanges() throws {
        var map = ShortcutMap()
        try map.set(KeyShortcut("b"), for: "edit.razor")
        try map.set(nil, for: "markers.add")
        let data = try JSONEncoder().encode(map)
        let back = try JSONDecoder().decode(ShortcutMap.self, from: data)
        XCTAssertEqual(back, map)
        XCTAssertEqual(back.shortcut(for: "edit.razor"), KeyShortcut("b"))
        XCTAssertNil(back.shortcut(for: "markers.add"))
        XCTAssertEqual(back.shortcut(for: "edit.split"), KeyShortcut("k", .command))

        // An action a later version dropped is ignored.
        let old = #"{"custom":{"edit.gone":{"key":"g","modifiers":0}},"cleared":["edit.alsoGone"]}"#
        let decoded = try JSONDecoder().decode(ShortcutMap.self, from: Data(old.utf8))
        XCTAssertTrue(decoded.isDefault)
    }

    func testCatalogEncodes() throws {
        let data = try ActionCatalog.standard.json()
        let back = try JSONDecoder().decode(ActionCatalog.self, from: data)
        XCTAssertEqual(back, ActionCatalog.standard)
        XCTAssertEqual(back.actions.count, ActionSpec.all.count)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["format"] as? Int, ActionCatalog.currentFormat)
        let actions = try XCTUnwrap(object["actions"] as? [[String: Any]])
        let speed = try XCTUnwrap(actions.first { $0["id"] as? String == "speed.set" })
        let parameter = try XCTUnwrap(speed["parameter"] as? [String: Any])
        XCTAssertEqual(parameter["type"] as? String, "number")
        XCTAssertEqual(parameter["minimum"] as? Double, Project.speedRange.lowerBound)
        XCTAssertEqual(parameter["required"] as? Bool, true)
        let split = try XCTUnwrap(actions.first { $0["id"] as? String == "edit.split" })
        XCTAssertEqual(split["effect"] as? String, "edit")
        XCTAssertNotNil(split["shortcut"])
    }

    func testArgumentsEncodeAndCheck() throws {
        let values: [ActionArgument] = [.number(0.5), .integer(3), .text("Hi"), .choice("a"), .time(Time(seconds: 1)),
                                        .flag(true), .id(UUID())]
        for value in values {
            let data = try JSONEncoder().encode(value)
            XCTAssertEqual(try JSONDecoder().decode(ActionArgument.self, from: data), value)
        }
        let json = #"{"type":"time","value":705600000}"#
        XCTAssertEqual(try JSONDecoder().decode(ActionArgument.self, from: Data(json.utf8)), .time(Time(seconds: 1)))

        let speed = try XCTUnwrap(ActionSpec.find("speed.set"))
        XCTAssertFalse(speed.accepts(nil))                // required
        XCTAssertTrue(speed.accepts(.number(2)))
        XCTAssertTrue(speed.accepts(.integer(2)))
        XCTAssertFalse(speed.accepts(.number(100)))       // out of range
        XCTAssertFalse(speed.accepts(.number(.nan)))
        XCTAssertFalse(speed.accepts(.text("fast")))
        let roll = try XCTUnwrap(ActionSpec.find("trim.rollLeft"))
        XCTAssertEqual(roll.resolve(nil), .integer(1))    // the default
        XCTAssertEqual(roll.resolve(.integer(5)), .integer(5))
        XCTAssertNil(roll.resolve(.integer(0)))
        XCTAssertEqual(roll.resolve(.number(2)), .number(2))
        XCTAssertEqual(ActionArgument.number(2).integer, 2)
        XCTAssertNil(ActionArgument.number(2.5).integer)
        let split = try XCTUnwrap(ActionSpec.find("edit.split"))
        XCTAssertTrue(split.accepts(nil))
        XCTAssertNil(split.resolve(.integer(1)))
    }
}
