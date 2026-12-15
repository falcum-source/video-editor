import Foundation

// The editor's commands, described once: menus, keyboard shortcuts, gestures, the command palette and (later) an
// assistant all use the same list (ActionList.swift). Here is only what an action is and its machine-readable
// catalogue; what each one does is the app's (App/Sources/Engine/EditorActions.swift).

/// Where an action is listed in menus, the command palette and the shortcuts editor.
public enum ActionCategory: String, Codable, CaseIterable, Sendable {
    case file, media, edit, trim, marks, playback, markers, clip, speed, effects, transitions, text, color, audio,
         tracks, sequence, transcript, view

    public var title: String {
        switch self {
        case .file: return "File"
        case .media: return "Media"
        case .edit: return "Edit"
        case .trim: return "Trim"
        case .marks: return "Marks"
        case .playback: return "Playback"
        case .markers: return "Markers"
        case .clip: return "Clip"
        case .speed: return "Speed"
        case .effects: return "Effects"
        case .transitions: return "Transitions"
        case .text: return "Titles and captions"
        case .color: return "Colour"
        case .audio: return "Audio"
        case .tracks: return "Tracks"
        case .sequence: return "Sequence"
        case .transcript: return "Transcript"
        case .view: return "View"
        }
    }
}

/// What running an action does, for an assistant (and for screens that want to say so).
public enum ActionEffect: String, Codable, Sendable {
    /// Changes the project as one undo step.
    case edit
    /// Moves the playhead, plays, or changes the selection or the timeline shown; nothing to undo.
    case navigation
    /// Analyses media in the background first (seconds to minutes), then changes the project as one undo step.
    case background
    /// Asks the screens to open something (the export sheet, the command palette…); changes nothing by itself.
    case interface
}

/// A value given to an action that takes one (`ActionSpec.parameter`). JSON: `{"type": "number", "value": 0.5}`;
/// times are whole flicks (`{"type": "time", "value": 705600000}` is one second); ids are UUID strings
/// (`{"type": "id", "value": "…"}`).
public enum ActionArgument: Hashable, Codable, Sendable {
    case number(Double)
    case integer(Int)
    case text(String)
    case choice(String)
    case time(Time)
    case flag(Bool)
    case id(UUID)

    public var number: Double? {
        switch self {
        case .number(let v): return v
        case .integer(let v): return Double(v)
        default: return nil
        }
    }
    public var integer: Int? {
        switch self {
        case .integer(let v): return v
        case .number(let v) where v.isFinite && v.rounded() == v && abs(v) < 1e15: return Int(v)
        default: return nil
        }
    }
    public var text: String? {
        switch self {
        case .text(let v), .choice(let v): return v
        default: return nil
        }
    }
    public var time: Time? { if case .time(let v) = self { return v }; return nil }
    public var flag: Bool? { if case .flag(let v) = self { return v }; return nil }
    public var id: UUID? { if case .id(let v) = self { return v }; return nil }

    enum CodingKeys: String, CodingKey { case type, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .type)
        // An id is written as "id", or as the kind of thing it names.
        guard let type = name == "id" ? .clip : ActionParameter.Kind(rawValue: name) else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown argument type \(name)")
        }
        switch type {
        case .number: self = .number(try c.decode(Double.self, forKey: .value))
        case .integer: self = .integer(try c.decode(Int.self, forKey: .value))
        case .text: self = .text(try c.decode(String.self, forKey: .value))
        case .choice: self = .choice(try c.decode(String.self, forKey: .value))
        case .time: self = .time(Time(flicks: try c.decode(Int64.self, forKey: .value)))
        case .flag: self = .flag(try c.decode(Bool.self, forKey: .value))
        case .clip, .media, .track, .marker: self = .id(try c.decode(UUID.self, forKey: .value))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .number(let v): try c.encode(ActionParameter.Kind.number, forKey: .type); try c.encode(v, forKey: .value)
        case .integer(let v): try c.encode(ActionParameter.Kind.integer, forKey: .type); try c.encode(v, forKey: .value)
        case .text(let v): try c.encode(ActionParameter.Kind.text, forKey: .type); try c.encode(v, forKey: .value)
        case .choice(let v): try c.encode(ActionParameter.Kind.choice, forKey: .type); try c.encode(v, forKey: .value)
        case .time(let v): try c.encode(ActionParameter.Kind.time, forKey: .type); try c.encode(v.flicks, forKey: .value)
        case .flag(let v): try c.encode(ActionParameter.Kind.flag, forKey: .type); try c.encode(v, forKey: .value)
        case .id(let v): try c.encode("id", forKey: .type); try c.encode(v, forKey: .value)
        }
    }
}

/// The one value an action may take. Encoded like a JSON Schema property: `type`, `description`, `minimum`,
/// `maximum`, `enum`, `default`, plus `required`.
public struct ActionParameter: Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case number, integer, text, choice, time, flag
        /// The id of a clip, a media item, a track or a marker of the project.
        case clip, media, track, marker
    }

    public var name: String
    public var kind: Kind
    public var summary: String
    public var minimum: Double?
    public var maximum: Double?
    /// For `.choice`: the values it takes.
    public var choices: [String]?
    /// Used when no argument is given; nil with `required`.
    public var defaultValue: ActionArgument?
    /// Without an argument the action does nothing (and is listed as not possible).
    public var required: Bool

    public init(_ name: String, _ kind: Kind, _ summary: String, minimum: Double? = nil, maximum: Double? = nil,
                choices: [String]? = nil, defaultValue: ActionArgument? = nil, required: Bool = false) {
        self.name = name
        self.kind = kind
        self.summary = summary
        self.minimum = minimum
        self.maximum = maximum
        self.choices = choices
        self.defaultValue = defaultValue
        self.required = required
    }

    enum CodingKeys: String, CodingKey {
        case name, kind = "type", summary = "description", minimum, maximum, choices = "enum",
             defaultValue = "default", required
    }

    /// Whether a value fits this parameter (its kind, range and choices).
    public func accepts(_ argument: ActionArgument) -> Bool {
        switch (kind, argument) {
        case (.number, _):
            guard let v = argument.number, v.isFinite else { return false }
            return inRange(v)
        case (.integer, _):
            guard let v = argument.integer else { return false }
            return inRange(Double(v))
        case (.text, .text): return true
        case (.choice, .choice(let v)), (.choice, .text(let v)): return choices?.contains(v) ?? true
        case (.time, .time(let v)): return v >= .zero
        case (.flag, .flag): return true
        case (.clip, .id), (.media, .id), (.track, .id), (.marker, .id): return true
        default: return false
        }
    }

    private func inRange(_ v: Double) -> Bool {
        if let minimum, v < minimum { return false }
        if let maximum, v > maximum { return false }
        return true
    }
}

/// One command: its stable id (`"edit.split"`; ids never change, saved shortcuts and an assistant refer to them),
/// how it is shown and its default shortcut.
public struct ActionSpec: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var title: String
    public var category: ActionCategory
    /// An SF Symbol name.
    public var symbol: String
    /// One sentence on what it does, for the command palette and an assistant.
    public var summary: String
    public var shortcut: KeyShortcut?
    public var parameter: ActionParameter?
    public var effect: ActionEffect

    public init(_ id: String, _ title: String, _ category: ActionCategory, symbol: String, shortcut: KeyShortcut? = nil,
                effect: ActionEffect = .edit, parameter: ActionParameter? = nil, summary: String) {
        self.id = id
        self.title = title
        self.category = category
        self.symbol = symbol
        self.summary = summary
        self.shortcut = shortcut
        self.parameter = parameter
        self.effect = effect
    }

    public static func find(_ id: String) -> ActionSpec? { byID[id] }
    private static let byID: [String: ActionSpec] = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    /// The argument the action runs with: the one given if it fits, else the parameter's default. nil when it
    /// takes none, or a required one is missing or doesn't fit.
    public func resolve(_ argument: ActionArgument?) -> ActionArgument? {
        guard let parameter else { return nil }
        if let argument { return parameter.accepts(argument) ? argument : nil }
        return parameter.defaultValue
    }

    /// Whether an action can run with this argument as far as its description goes (the app also checks the
    /// project: `EditorAction.isEnabled`).
    public func accepts(_ argument: ActionArgument?) -> Bool {
        guard let parameter else { return true }
        if let argument { return parameter.accepts(argument) }
        return !parameter.required
    }
}

/// Every action, as one JSON document: for an assistant that edits through actions (docs/later-ideas.md), and for
/// tests. `ActionCatalog.standard.json()`.
public struct ActionCatalog: Codable, Hashable, Sendable {
    /// Raised when an action's meaning or argument changes (ids are never reused).
    public static let currentFormat = 1

    public struct Category: Codable, Hashable, Sendable {
        public var id: ActionCategory
        public var title: String
    }

    public var format: Int
    /// How arguments are written and how times count, in words.
    public var conventions: [String]
    public var categories: [Category]
    public var actions: [ActionSpec]

    public init(actions: [ActionSpec]) {
        format = ActionCatalog.currentFormat
        conventions = [
            "Run an action by its id, with at most one argument written as {\"type\": <parameter type>, \"value\": <value>}.",
            "Times are whole flicks: 705600000 flicks are one second. Ids are UUID strings.",
            "Actions act on the selected clip and the playhead unless their parameter says otherwise.",
            "Effect 'edit' and 'background' actions are one undo step each; 'edit.undo' takes the last one back.",
        ]
        categories = ActionCategory.allCases.map { Category(id: $0, title: $0.title) }
        self.actions = actions
    }

    public static var standard: ActionCatalog { ActionCatalog(actions: ActionSpec.all) }

    public func json(pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }
}
