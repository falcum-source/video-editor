import Foundation

// Keyboard shortcuts for the editing actions (Actions.swift): what a shortcut is, and the user's map of shortcuts
// with conflict checks. Plain values, so the app keeps the map in its settings and the rules are tested here.

/// The modifier keys held with a key.
public struct KeyModifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let shift = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let control = KeyModifiers(rawValue: 1 << 3)

    /// In the order Apple's menus show them: ⌃⌥⇧⌘.
    public var symbols: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "") + (contains(.shift) ? "⇧" : "")
            + (contains(.command) ? "⌘" : "")
    }
}

/// A key that types no character.
public enum NamedKey: String, Codable, CaseIterable, Sendable {
    case leftArrow, rightArrow, upArrow, downArrow
    case delete, forwardDelete, escape, space, `return`, tab
    case home, end, pageUp, pageDown

    public var symbol: String {
        switch self {
        case .leftArrow: return "←"
        case .rightArrow: return "→"
        case .upArrow: return "↑"
        case .downArrow: return "↓"
        case .delete: return "⌫"
        case .forwardDelete: return "⌦"
        case .escape: return "⎋"
        case .space: return "Space"
        case .return: return "↩"
        case .tab: return "⇥"
        case .home: return "↖"
        case .end: return "↘"
        case .pageUp: return "⇞"
        case .pageDown: return "⇟"
        }
    }
}

/// One key with its modifiers, e.g. ⇧⌘Z. `key` is one lower-case character as on an unshifted US keyboard ("z",
/// "=", ",") or a `NamedKey`'s raw value ("leftArrow"). Built through `init`, so equal shortcuts compare equal.
public struct KeyShortcut: Hashable, Codable, Sendable, CustomStringConvertible {
    public private(set) var key: String
    public private(set) var modifiers: KeyModifiers

    public init(_ key: String, _ modifiers: KeyModifiers = []) {
        let (normal, shifted) = KeyShortcut.normalize(key)
        self.key = normal
        self.modifiers = shifted ? modifiers.union(.shift) : modifiers
    }

    public init(_ key: NamedKey, _ modifiers: KeyModifiers = []) {
        self.key = key.rawValue
        self.modifiers = modifiers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let key = try c.decode(String.self, forKey: .key)
        let modifiers = try c.decodeIfPresent(KeyModifiers.self, forKey: .modifiers) ?? []
        self.init(key, modifiers)
    }

    public var namedKey: NamedKey? { NamedKey(rawValue: key) }

    /// One character or a named key; no empty or several-character keys.
    public var isValid: Bool { namedKey != nil || key.count == 1 }

    /// As shown in menus and the shortcuts editor: "⇧⌘Z", "⌥←", "Space".
    public var display: String {
        let name = namedKey?.symbol ?? key.uppercased()
        return modifiers.symbols + name
    }

    public var description: String { display }

    /// Characters typed with Shift on a US keyboard, back to their key: a shortcut is about the key, so "+" is
    /// Shift and the "=" key. A capital letter is Shift and the letter. " " is the space bar.
    static func normalize(_ key: String) -> (String, shifted: Bool) {
        if key == " " { return (NamedKey.space.rawValue, false) }
        if NamedKey(rawValue: key) != nil { return (key, false) }
        guard key.count == 1 else { return (key, false) }
        if let unshifted = shiftedCharacters[key] { return (unshifted, true) }
        let lower = key.lowercased()
        return (lower, lower != key)
    }

    static let shiftedCharacters: [String: String] = [
        "+": "=", "_": "-", "<": ",", ">": ".", "?": "/", ":": ";", "\"": "'", "{": "[", "}": "]", "|": "\\",
        "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
    ]

    /// Shortcuts the system keeps for itself on iPad (home, app switcher, Spotlight, screenshots, dock): they
    /// never reach the app, so they can't be given to an action.
    public static let reserved: Set<KeyShortcut> = [
        KeyShortcut("h", .command), KeyShortcut("q", .command), KeyShortcut(.tab, .command),
        KeyShortcut(.space, .command), KeyShortcut("3", [.command, .shift]), KeyShortcut("4", [.command, .shift]),
        KeyShortcut("5", [.command, .shift]), KeyShortcut("d", [.command, .option]),
    ]
}

/// Why a shortcut couldn't be set.
public enum ShortcutError: Error, Equatable, Sendable {
    /// No action has this id.
    case unknownAction(String)
    /// Not one key (`KeyShortcut.isValid`).
    case invalidKey
    /// The system keeps it (`KeyShortcut.reserved`).
    case reserved
    /// Other actions have it; set again with `replacing: true` to take it from them.
    case conflict([String])
}

/// The user's shortcuts: the actions' defaults with their changes. Only the changes are saved, so a new default in
/// a later version reaches users who didn't change that action.
public struct ShortcutMap: Hashable, Codable, Sendable {
    /// Shortcuts the user gave, by action id.
    public private(set) var custom: [String: KeyShortcut] = [:]
    /// Actions whose default the user took away.
    public private(set) var cleared: Set<String> = []
    /// The defaults, by action id, in the catalogue's order of ids (not saved).
    public let defaults: [String: KeyShortcut]
    private let order: [String]

    public init(actions: [ActionSpec] = ActionSpec.all) {
        var defaults: [String: KeyShortcut] = [:]
        for action in actions { defaults[action.id] = action.shortcut }
        self.defaults = defaults
        order = actions.map(\.id)
    }

    enum CodingKeys: String, CodingKey { case custom, cleared }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let known = Set(order)
        // Actions a later version removed are dropped.
        let custom = try c.decodeIfPresent([String: KeyShortcut].self, forKey: .custom) ?? [:]
        self.custom = custom.filter { known.contains($0.key) && $0.value.isValid }
        cleared = (try c.decodeIfPresent(Set<String>.self, forKey: .cleared) ?? []).intersection(known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(custom, forKey: .custom)
        try c.encode(cleared, forKey: .cleared)
    }

    public static func == (a: ShortcutMap, b: ShortcutMap) -> Bool {
        a.custom == b.custom && a.cleared == b.cleared && a.defaults == b.defaults
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(custom)
        hasher.combine(cleared)
    }

    /// Nothing changed from the defaults.
    public var isDefault: Bool { custom.isEmpty && cleared.isEmpty }

    /// The shortcut an action has now (nil: none).
    public func shortcut(for id: String) -> KeyShortcut? {
        if cleared.contains(id) { return nil }
        return custom[id] ?? defaults[id]
    }

    /// Every action with a shortcut, by id.
    public var bindings: [String: KeyShortcut] {
        var out: [String: KeyShortcut] = [:]
        for id in order { if let shortcut = self.shortcut(for: id) { out[id] = shortcut } }
        return out
    }

    /// The action a shortcut runs. Where two have it (a default added later than a user's own choice), the user's
    /// own choice wins, then the earlier action in the catalogue.
    public func action(for shortcut: KeyShortcut) -> String? {
        if let own = order.first(where: { custom[$0] == shortcut && !cleared.contains($0) }) { return own }
        return order.first { self.shortcut(for: $0) == shortcut }
    }

    /// The other actions that have this shortcut now.
    public func actions(using shortcut: KeyShortcut, except id: String? = nil) -> [String] {
        order.filter { $0 != id && self.shortcut(for: $0) == shortcut }
    }

    /// Shortcuts that more than one action has, with those actions in catalogue order. Empty for the defaults.
    public var conflicts: [KeyShortcut: [String]] {
        var users: [KeyShortcut: [String]] = [:]
        for id in order { if let shortcut = self.shortcut(for: id) { users[shortcut, default: []].append(id) } }
        return users.filter { $0.value.count > 1 }
    }

    /// Gives an action a shortcut (nil: none). Throws `.conflict` with the actions that have it unless
    /// `replacing`; with `replacing` those actions lose it (as Premiere's shortcut editor does) and their ids are
    /// returned.
    @discardableResult
    public mutating func set(_ shortcut: KeyShortcut?, for id: String, replacing: Bool = false) throws -> [String] {
        guard order.contains(id) else { throw ShortcutError.unknownAction(id) }
        guard let shortcut else {
            assign(nil, to: id)
            return []
        }
        guard shortcut.isValid else { throw ShortcutError.invalidKey }
        guard !KeyShortcut.reserved.contains(shortcut) else { throw ShortcutError.reserved }
        let others = actions(using: shortcut, except: id)
        if !others.isEmpty, !replacing { throw ShortcutError.conflict(others) }
        for other in others { assign(nil, to: other) }
        assign(shortcut, to: id)
        return others
    }

    /// One action back to its default shortcut. The default may now clash with another action's own choice:
    /// `conflicts` shows it.
    public mutating func reset(_ id: String) {
        custom[id] = nil
        cleared.remove(id)
    }

    public mutating func resetAll() {
        custom = [:]
        cleared = []
    }

    private mutating func assign(_ shortcut: KeyShortcut?, to id: String) {
        let standard = defaults[id]
        if shortcut == standard {
            custom[id] = nil
            cleared.remove(id)
        } else if let shortcut {
            custom[id] = shortcut
            cleared.remove(id)
        } else {
            custom[id] = nil
            cleared.insert(id)
        }
    }
}
