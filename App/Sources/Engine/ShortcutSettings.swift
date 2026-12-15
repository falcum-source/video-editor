import Combine
import EditorCore
import Foundation
import UIKit

/// The user's keyboard shortcuts (Settings → Shortcuts), kept in UserDefaults: only what differs from the defaults.
/// Observe it to redraw a shortcuts editor or the key commands. From the main thread.
final class ShortcutSettings: ObservableObject {
    static let shared = ShortcutSettings()
    static let defaultsKey = "editorShortcuts"

    @Published private(set) var map: ShortcutMap
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: ShortcutSettings.defaultsKey),
           let saved = try? JSONDecoder().decode(ShortcutMap.self, from: data) {
            map = saved
        } else {
            map = ShortcutMap()
        }
    }

    func shortcut(for actionID: String) -> KeyShortcut? { map.shortcut(for: actionID) }

    func actionID(for shortcut: KeyShortcut) -> String? { map.action(for: shortcut) }

    /// Shortcuts that several actions have (after a reset of one, or a new default); the editor marks them.
    var conflicts: [KeyShortcut: [String]] { map.conflicts }

    /// Gives an action a shortcut (nil: none). Throws `ShortcutError`: `.conflict(ids)` when other actions have it
    /// (ask the user, then set again with `replacing: true`, which takes it from them and returns their ids),
    /// `.reserved` for a system shortcut, `.invalidKey`, `.unknownAction`.
    @discardableResult
    func set(_ shortcut: KeyShortcut?, for actionID: String, replacing: Bool = false) throws -> [String] {
        var next = map
        let lost = try next.set(shortcut, for: actionID, replacing: replacing)
        apply(next)
        return lost
    }

    func reset(_ actionID: String) {
        var next = map
        next.reset(actionID)
        apply(next)
    }

    func resetAll() {
        var next = map
        next.resetAll()
        apply(next)
    }

    private func apply(_ next: ShortcutMap) {
        guard next != map else { return }
        map = next
        if next.isDefault {
            defaults.removeObject(forKey: ShortcutSettings.defaultsKey)
        } else if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: ShortcutSettings.defaultsKey)
        }
    }
}

// MARK: - Hardware keyboard

extension KeyShortcut {
    /// The key pressed, as a shortcut: named keys by their key code, others by their character on the keyboard
    /// with Shift taken back off (US layout). nil for a key that is only a modifier.
    init?(press key: UIKey) {
        let modifiers = KeyModifiers(key.modifierFlags)
        if let named = KeyShortcut.namedKeys[key.keyCode] {
            self.init(named, modifiers)
            return
        }
        let typed = key.charactersIgnoringModifiers
        guard typed.count == 1 else { return nil }
        self.init(typed, modifiers)
    }

    private static let namedKeys: [UIKeyboardHIDUsage: NamedKey] = [
        .keyboardLeftArrow: .leftArrow, .keyboardRightArrow: .rightArrow, .keyboardUpArrow: .upArrow,
        .keyboardDownArrow: .downArrow, .keyboardDeleteOrBackspace: .delete, .keyboardDeleteForward: .forwardDelete,
        .keyboardEscape: .escape, .keyboardSpacebar: .space, .keyboardReturnOrEnter: .return, .keyboardTab: .tab,
        .keyboardHome: .home, .keyboardEnd: .end, .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
    ]

    /// The `input` of a `UIKeyCommand` for this shortcut.
    var keyCommandInput: String {
        switch namedKey {
        case .leftArrow?: return UIKeyCommand.inputLeftArrow
        case .rightArrow?: return UIKeyCommand.inputRightArrow
        case .upArrow?: return UIKeyCommand.inputUpArrow
        case .downArrow?: return UIKeyCommand.inputDownArrow
        case .delete?: return "\u{8}"
        case .forwardDelete?: return UIKeyCommand.inputDelete
        case .escape?: return UIKeyCommand.inputEscape
        case .space?: return " "
        case .return?: return "\r"
        case .tab?: return "\t"
        case .home?: return UIKeyCommand.inputHome
        case .end?: return UIKeyCommand.inputEnd
        case .pageUp?: return UIKeyCommand.inputPageUp
        case .pageDown?: return UIKeyCommand.inputPageDown
        case nil: return key
        }
    }

    var keyCommandModifiers: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.alternate) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }
}

extension KeyModifiers {
    init(_ flags: UIKeyModifierFlags) {
        var modifiers: KeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        self = modifiers
    }
}
