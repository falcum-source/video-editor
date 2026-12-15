import Combine
import EditorCore
import Foundation
import UIKit

// The action registry for the screens: menus, hardware-keyboard shortcuts, Pencil and trackpad gestures and a
// command palette run the editor's commands by id (EditorActions.swift; the list: Core's ActionList.swift).
// docs/effects-and-keyframes.md, "Actions and shortcuts".
extension EditorModel {
    // MARK: Actions

    /// Every action, in menu order.
    var actions: [EditorAction] { EditorAction.all }

    /// The actions grouped for menus, in menu order.
    var actionsByCategory: [(category: ActionCategory, actions: [EditorAction])] {
        ActionCategory.allCases.compactMap { category -> (category: ActionCategory, actions: [EditorAction])? in
            let list = EditorAction.all.filter { $0.category == category }
            return list.isEmpty ? nil : (category, list)
        }
    }

    func action(_ id: String) -> EditorAction? { EditorAction.named(id) }

    /// Whether an action can run now (for greying out a menu item or palette row).
    func canPerform(actionID: String, argument: ActionArgument? = nil) -> Bool {
        EditorAction.named(actionID)?.isEnabled(self, argument: argument) ?? false
    }

    /// Runs an action. True when it did something (background work: when it started); false, changing nothing,
    /// for an unknown id or when it isn't possible now. Edits are one undo step each.
    @discardableResult
    func perform(actionID: String, argument: ActionArgument? = nil) -> Bool {
        EditorAction.named(actionID)?.perform(self, argument: argument) ?? false
    }

    /// The same, waiting for background work (analysis, captions…) to end. For an assistant and tests.
    @MainActor
    @discardableResult
    func performAndWait(actionID: String, argument: ActionArgument? = nil) async -> Bool {
        guard let action = EditorAction.named(actionID) else { return false }
        return await action.performAndWait(self, argument: argument)
    }

    /// Actions for a command palette's search: words of the query in the title first, then in the description,
    /// category or id. Every action for an empty query. Possible ones first.
    func searchActions(_ query: String) -> [EditorAction] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return EditorAction.all }
        let scored: [(EditorAction, Int)] = EditorAction.all.compactMap { action -> (EditorAction, Int)? in
            let title = action.title.lowercased()
            let rest = [action.summary, action.category.title, action.id].joined(separator: " ").lowercased()
            var score = 0
            for word in words {
                if title.hasPrefix(word) { score += 3 } else if title.contains(word) { score += 2 } else if rest.contains(word) {
                    score += 1
                } else { return nil }
            }
            if action.isEnabled(self) { score += 10 }
            return (action, score)
        }
        return scored.enumerated().sorted { a, b in
            a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset
        }.map(\.element.0)
    }

    /// What `.interface` actions ask the screens to do (open the export sheet, zoom the timeline…). Delivered on
    /// the main thread.
    var interfaceRequests: AnyPublisher<EditorInterfaceRequest, Never> {
        NotificationCenter.default.publisher(for: .editorInterfaceRequest, object: self)
            .compactMap { $0.userInfo?["request"] as? EditorInterfaceRequest }
            .eraseToAnyPublisher()
    }

    // MARK: Shortcuts

    /// The user's shortcuts (saved in UserDefaults). Observe it for a shortcuts editor.
    var shortcuts: ShortcutSettings { ShortcutSettings.shared }

    /// The shortcut an action has now (the user's, else its default); nil for none.
    func shortcut(for actionID: String) -> KeyShortcut? { shortcuts.shortcut(for: actionID) }

    /// Gives an action a shortcut (nil: none), saved at once. Throws `ShortcutError.conflict(ids)` when other
    /// actions have it, unless `replacing` (they lose it; their ids are returned), `.reserved` for a shortcut the
    /// system keeps, `.invalidKey`.
    @discardableResult
    func setShortcut(_ shortcut: KeyShortcut?, for actionID: String, replacing: Bool = false) throws -> [String] {
        try shortcuts.set(shortcut, for: actionID, replacing: replacing)
    }

    func resetShortcut(for actionID: String) { shortcuts.reset(actionID) }

    /// Every shortcut back to the defaults.
    func resetShortcuts() { shortcuts.resetAll() }

    /// The action a key runs. `key` is a character ("k", "K" means Shift-K, "+" means Shift-=) or a `NamedKey`
    /// raw value ("leftArrow").
    func action(forKey key: String, modifiers: KeyModifiers = []) -> EditorAction? {
        let shortcut = KeyShortcut(key, modifiers)
        return shortcuts.actionID(for: shortcut).flatMap(EditorAction.named)
    }

    /// The action a hardware key press runs (from `pressesBegan`).
    func action(for key: UIKey) -> EditorAction? {
        guard let shortcut = KeyShortcut(press: key) else { return nil }
        return shortcuts.actionID(for: shortcut).flatMap(EditorAction.named)
    }

    /// Runs the action of a key press if it has one and it is possible now. True when handled; otherwise pass the
    /// press on (`super.pressesBegan`). Don't call it while a text field is being typed in.
    @discardableResult
    func handleKeyPress(_ key: UIKey) -> Bool {
        guard let action = action(for: key) else { return false }
        return action.perform(self)
    }

    /// One `UIKeyCommand` per action with a shortcut, titled for the ⌘-hold overlay, its action id in
    /// `propertyList`. The responder's `selector` reads it back with `model.perform(keyCommand:)`.
    func keyCommands(action selector: Selector) -> [UIKeyCommand] {
        EditorAction.all.compactMap { action -> UIKeyCommand? in
            guard let shortcut = shortcut(for: action.id) else { return nil }
            let command = UIKeyCommand(title: action.title, image: UIImage(systemName: action.symbol),
                                       action: EditorModel.standardSelector(for: action.id) ?? selector,
                                       input: shortcut.keyCommandInput, modifierFlags: shortcut.keyCommandModifiers,
                                       propertyList: action.id)
            command.discoverabilityTitle = action.title
            // Space and the arrows would otherwise scroll or move the focus instead.
            command.wantsPriorityOverSystemBehavior = true
            if !action.isEnabled(self) { command.attributes = .disabled }
            return command
        }
    }

    /// The system's own edit action an action's key command uses instead of the responder's selector. Paste goes
    /// through `UIResponderStandardEditActions.paste(_:)` (the editor's responder answers it with `model.paste()`,
    /// or `paste(itemProviders:)` with `model.pasteMedia(_:)`): a paste the user starts that way reads the clipboard
    /// without iOS asking "Allow Paste?"; through `selector` it would read it on its own. Copy, cut and select all
    /// use the standard ones too, so the system's Edit menu and these commands don't both claim ⌘C, ⌘X and ⌘A (the
    /// responder answers `copy(_:)` with `model.perform(actionID: "edit.copy")`, and so on).
    static func standardSelector(for actionID: String) -> Selector? {
        switch actionID {
        case "media.paste": return #selector(UIResponderStandardEditActions.paste(_:))
        case "edit.copy": return #selector(UIResponderStandardEditActions.copy(_:))
        case "edit.cut": return #selector(UIResponderStandardEditActions.cut(_:))
        case "edit.selectAll": return #selector(UIResponderStandardEditActions.selectAll(_:))
        default: return nil
        }
    }

    /// Runs the action of a command made by `keyCommands(action:)`.
    @discardableResult
    func perform(keyCommand: UIKeyCommand) -> Bool {
        guard let id = keyCommand.propertyList as? String else { return false }
        return perform(actionID: id)
    }
}
