import Foundation

// Ready-made graphics built from shapes and titles (Graphics.swift): lower thirds, subscribe reminders, kill feeds,
// scoreboards, timers, badges, title cards, camera frames, callouts… (the list: `GraphicTemplate`). A template is
// only a few ordinary clips: each part goes on a video track of its own above the lowest one (new tracks are added
// where none is free), all at the same place and length and linked, so they move and trim together and each can
// still be edited on its own. With `nest`, they become one compound clip instead (Nesting.swift).
//
// Each template is laid out for the frame's shape (16:9, 9:16, 1:1: `TemplateAspect`), sized by the frame's shorter
// side and kept inside the part of the frame that apps don't cover (GraphicTemplateLayout.swift), and its in and out
// moves are stretched or shortened with its length. The designs: GraphicTemplateLibrary.swift.

public enum GraphicTemplate: String, Codable, CaseIterable, Sendable {
    // Lower thirds
    case lowerThird, lowerThirdNeon, lowerThirdSplit, lowerThirdMinimal, lowerThirdBadge
    // Social
    case subscribeButton, followReminder, likeSubscribeBar, socialHandle
    // Gaming
    case killFeed, killFeedStack, scoreboard, roundBanner, punchTitle, victoryBanner, clipOfTheWeek, highlightTag,
         playerCard
    // Timers
    case countdown, countdown321, countUpTimer, progressBar, startingSoon
    // Badges and alerts
    case liveBadge, chatBubble, followerAlert
    // Titles
    case introTitle, introTitleBold, chapterHeader, sectionDivider, quoteCard
    // Frames and screens
    case facecamFrame, webcamNeon, webcamCorners, webcamNamePlate, endScreen
    // Callouts
    case arrowCallout, circleCallout, emojiReaction

    public var title: String {
        switch self {
        case .lowerThird: return "Lower third"
        case .lowerThirdNeon: return "Neon lower third"
        case .lowerThirdSplit: return "Split lower third"
        case .lowerThirdMinimal: return "Minimal lower third"
        case .lowerThirdBadge: return "Badge lower third"
        case .subscribeButton: return "Subscribe button"
        case .followReminder: return "Follow reminder"
        case .likeSubscribeBar: return "Like and subscribe bar"
        case .socialHandle: return "Social handle"
        case .killFeed: return "Kill feed"
        case .killFeedStack: return "Multi-kill feed"
        case .scoreboard: return "Scoreboard"
        case .roundBanner: return "Round banner"
        case .punchTitle: return "Punch title"
        case .victoryBanner: return "Victory banner"
        case .clipOfTheWeek: return "Clip of the week"
        case .highlightTag: return "Highlight tag"
        case .playerCard: return "Player card"
        case .countdown: return "Countdown"
        case .countdown321: return "3-2-1 countdown"
        case .countUpTimer: return "Timer"
        case .progressBar: return "Progress bar"
        case .startingSoon: return "Starting soon"
        case .liveBadge: return "Live badge"
        case .chatBubble: return "Chat message"
        case .followerAlert: return "New follower alert"
        case .introTitle: return "Intro title"
        case .introTitleBold: return "Bold intro card"
        case .chapterHeader: return "Chapter header"
        case .sectionDivider: return "Section divider"
        case .quoteCard: return "Quote card"
        case .facecamFrame: return "Facecam frame"
        case .webcamNeon: return "Neon camera frame"
        case .webcamCorners: return "Corner camera frame"
        case .webcamNamePlate: return "Camera frame with name"
        case .endScreen: return "End screen"
        case .arrowCallout: return "Arrow callout"
        case .circleCallout: return "Circle callout"
        case .emojiReaction: return "Emoji reaction"
        }
    }

    /// How long it lasts when no length is asked for. nil: to the end of the timeline (at least 5 seconds).
    public var defaultDuration: Time? {
        switch self {
        case .progressBar, .facecamFrame, .webcamNeon, .webcamCorners, .webcamNamePlate, .countUpTimer: return nil
        case .countdown, .startingSoon, .endScreen: return nil
        case .countdown321, .punchTitle, .roundBanner, .introTitleBold, .emojiReaction: return Time(seconds: 3)
        case .subscribeButton, .killFeed, .killFeedStack, .followReminder, .highlightTag, .chatBubble,
             .followerAlert, .arrowCallout, .circleCallout, .sectionDivider, .victoryBanner:
            return Time(seconds: 4)
        case .scoreboard, .liveBadge: return Time(seconds: 6)
        case .quoteCard: return Time(seconds: 6)
        case .lowerThird, .lowerThirdNeon, .lowerThirdSplit, .lowerThirdMinimal, .lowerThirdBadge, .likeSubscribeBar,
             .socialHandle, .clipOfTheWeek, .playerCard, .introTitle, .chapterHeader:
            return Time(seconds: 5)
        }
    }

    /// The length its moves are designed for: at this length they take their own time; longer or shorter, they
    /// are stretched or shortened with it (half to twice as long).
    public var referenceDuration: Time { defaultDuration ?? Time(seconds: 5) }

    public var category: TemplateCategory {
        switch self {
        case .lowerThird, .lowerThirdNeon, .lowerThirdSplit, .lowerThirdMinimal, .lowerThirdBadge: return .lowerThirds
        case .subscribeButton, .followReminder, .likeSubscribeBar, .socialHandle: return .social
        case .killFeed, .killFeedStack, .scoreboard, .roundBanner, .punchTitle, .victoryBanner, .clipOfTheWeek,
             .highlightTag, .playerCard: return .gaming
        case .countdown, .countdown321, .countUpTimer, .progressBar, .startingSoon: return .timers
        case .liveBadge, .chatBubble, .followerAlert: return .badges
        case .introTitle, .introTitleBold, .chapterHeader, .sectionDivider, .quoteCard: return .titles
        case .facecamFrame, .webcamNeon, .webcamCorners, .webcamNamePlate, .endScreen: return .frames
        case .arrowCallout, .circleCallout, .emojiReaction: return .callouts
        }
    }

    /// Words to find it by, besides its title and category (lower case).
    public var tags: [String] {
        switch self {
        case .lowerThird: return ["name", "intro", "classic", "bar"]
        case .lowerThirdNeon: return ["name", "glow", "neon", "outline"]
        case .lowerThirdSplit: return ["name", "two colour", "blocks"]
        case .lowerThirdMinimal: return ["name", "clean", "simple", "line"]
        case .lowerThirdBadge: return ["name", "gamer", "handle", "tag", "rank"]
        case .subscribeButton: return ["youtube", "button", "reminder", "cta"]
        case .followReminder: return ["twitch", "follow", "reminder", "cta", "star"]
        case .likeSubscribeBar: return ["like", "comment", "subscribe", "cta", "reminder"]
        case .socialHandle: return ["handle", "username", "socials", "at"]
        case .killFeed: return ["kill", "elimination", "fps", "feed", "frag"]
        case .killFeedStack: return ["kill", "multi kill", "triple", "fps", "feed", "frag"]
        case .scoreboard: return ["score", "round", "match", "teams", "esports", "counter"]
        case .roundBanner: return ["round", "match point", "overtime", "banner"]
        case .punchTitle: return ["gg", "ace", "clutch", "hype", "big text", "impact"]
        case .victoryBanner: return ["win", "victory", "gg", "result", "match"]
        case .clipOfTheWeek: return ["highlight", "clip", "best play", "weekly", "montage"]
        case .highlightTag: return ["highlight", "replay", "corner", "tag"]
        case .playerCard: return ["player", "stats", "mvp", "profile", "esports"]
        case .countdown: return ["timer", "seconds", "ring", "clock"]
        case .countdown321: return ["timer", "3 2 1", "get ready", "start"]
        case .countUpTimer: return ["timer", "stopwatch", "clock", "speedrun", "count up"]
        case .progressBar: return ["progress", "bar", "loading", "timeline"]
        case .startingSoon: return ["stream", "intro", "waiting", "break", "countdown", "screen"]
        case .liveBadge: return ["live", "stream", "on air", "red", "badge"]
        case .chatBubble: return ["chat", "message", "comment", "viewer", "bubble"]
        case .followerAlert: return ["alert", "follower", "notification", "stream", "new"]
        case .introTitle: return ["intro", "title", "opening", "episode"]
        case .introTitleBold: return ["intro", "title", "card", "bold", "opening"]
        case .chapterHeader: return ["chapter", "section", "part", "header"]
        case .sectionDivider: return ["section", "divider", "part", "header", "line"]
        case .quoteCard: return ["quote", "text", "comment", "card"]
        case .facecamFrame: return ["webcam", "camera", "facecam", "border", "glow"]
        case .webcamNeon: return ["webcam", "camera", "facecam", "border", "neon", "glow"]
        case .webcamCorners: return ["webcam", "camera", "facecam", "corners", "brackets"]
        case .webcamNamePlate: return ["webcam", "camera", "facecam", "name", "border"]
        case .endScreen: return ["outro", "end card", "watch next", "videos", "subscribe"]
        case .arrowCallout: return ["arrow", "pointer", "look", "annotation"]
        case .circleCallout: return ["circle", "ring", "spot", "annotation", "highlight"]
        case .emojiReaction: return ["emoji", "reaction", "sticker", "fire", "funny"]
        }
    }

    /// The templates of a category, in the order to offer them.
    public static func all(in category: TemplateCategory) -> [GraphicTemplate] {
        allCases.filter { $0.category == category }
    }

    /// Templates whose title, category or tags hold every word of `query` (case and accents ignored; a word
    /// matches the start of a word there, or the middle of the title), best first: title matches before tag
    /// matches, then in the usual order. An empty query gives them all (of the category).
    public static func search(_ query: String, in category: TemplateCategory? = nil) -> [GraphicTemplate] {
        let pool = category.map(all(in:)) ?? allCases
        let words = TemplateSearch.words(query)
        guard !words.isEmpty else { return pool }
        var scored: [(GraphicTemplate, Int, Int)] = []
        for (i, t) in pool.enumerated() {
            let title = TemplateSearch.normalized(t.title)
            let titleWords = TemplateSearch.words(t.title)
            let other = TemplateSearch.words(([t.category.title] + t.tags).joined(separator: " "))
            var score = 0
            var all = true
            for w in words {
                if titleWords.contains(where: { $0.hasPrefix(w) }) { score += 3 }
                else if title.contains(w) { score += 2 }
                else if other.contains(where: { $0.hasPrefix(w) }) { score += 1 }
                else { all = false; break }
            }
            if all { scored.append((t, score, i)) }
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }.map(\.0)
    }

    /// The words it can be given (`TemplateOptions`), in the order to ask for them; with what they show when not
    /// given. "text" and "detail" are `TemplateOptions.text` and `detail`, the rest `TemplateOptions.fields`.
    public var fields: [TemplateField] {
        typealias F = TemplateField
        switch self {
        case .lowerThird, .lowerThirdNeon, .lowerThirdSplit, .lowerThirdMinimal:
            return [F("text", "Name", "Your Name"), F("detail", "Role", "What you do")]
        case .lowerThirdBadge:
            return [F("text", "Name", "Your Name"), F("detail", "Handle", "@yourhandle"), F("tag", "Badge", "PRO")]
        case .subscribeButton: return [F("text", "Button", "SUBSCRIBE")]
        case .followReminder: return [F("text", "Message", "FOLLOW FOR MORE"), F("detail", "Channel", "@yourchannel")]
        case .likeSubscribeBar:
            return [F("text", "First", "LIKE"), F("detail", "Second", "COMMENT"), F("third", "Third", "SUBSCRIBE")]
        case .socialHandle: return [F("text", "Handle", "@yourhandle"), F("detail", "Where", "")]
        case .killFeed: return [F("text", "Player", "Player1"), F("detail", "Opponent", "Player2")]
        case .killFeedStack:
            return [F("text", "Player", "Player1"), F("detail", "First opponent", "Enemy1"),
                    F("second", "Second opponent", "Enemy2"), F("third", "Third opponent", "Enemy3")]
        case .scoreboard:
            return [F("text", "Left team", "ALPHA"), F("detail", "Right team", "BRAVO"), F("score1", "Left score", "3"),
                    F("score2", "Right score", "2"), F("round", "Round", "ROUND 6")]
        case .roundBanner: return [F("text", "Round", "ROUND 5"), F("detail", "Note", "MATCH POINT")]
        case .punchTitle: return [F("text", "Word", "CLUTCH!"), F("detail", "Line under", "")]
        case .victoryBanner: return [F("text", "Word", "VICTORY"), F("detail", "Score", "13 - 7")]
        case .clipOfTheWeek: return [F("text", "Banner", "CLIP OF THE WEEK"), F("detail", "By", "by Player1")]
        case .highlightTag: return [F("text", "Tag", "HIGHLIGHT")]
        case .playerCard:
            return [F("text", "Name", "Player1"), F("detail", "Title", "MVP"), F("stats", "Stats", "24 / 3 / 7")]
        case .countdown, .progressBar: return []
        case .countdown321: return [F("text", "Over the numbers", "GET READY")]
        case .countUpTimer: return [F("text", "Label", "TIME")]
        case .startingSoon: return [F("text", "Title", "STARTING SOON"), F("detail", "Line under", "grab a drink")]
        case .liveBadge: return [F("text", "Badge", "LIVE")]
        case .chatBubble: return [F("text", "Name", "viewer42"), F("detail", "Message", "no way that just happened")]
        case .followerAlert: return [F("text", "Alert", "NEW FOLLOWER"), F("detail", "Name", "Username")]
        case .introTitle: return [F("text", "Title", "YOUR TITLE"), F("detail", "Subtitle", "Episode one")]
        case .introTitleBold: return [F("text", "Title", "LET'S GO"), F("detail", "Subtitle", "")]
        case .chapterHeader: return [F("text", "Title", "The comeback"), F("detail", "Chapter", "CHAPTER 1")]
        case .sectionDivider: return [F("text", "Title", "PART TWO")]
        case .quoteCard:
            return [F("text", "Quote", "Every round is a new chance.", multiline: true), F("detail", "Who", "Coach")]
        case .facecamFrame: return [F("text", "Label", "LIVE")]
        case .webcamNeon: return [F("text", "Label", "")]
        case .webcamCorners: return [F("text", "Label", "CAM")]
        case .webcamNamePlate: return [F("text", "Name", "Your Name")]
        case .endScreen:
            return [F("text", "Title", "THANKS FOR WATCHING"), F("detail", "Button", "SUBSCRIBE"),
                    F("video1", "First video label", "Watch next"), F("video2", "Second video label", "Best clip")]
        case .arrowCallout: return [F("text", "Label", "LOOK!")]
        case .circleCallout: return [F("text", "Label", "HERE")]
        case .emojiReaction: return [F("text", "Emoji", "🔥"), F("detail", "Caption", "")]
        }
    }

    /// Distinct palettes make the collections recognizable, while both swatches stay editable.
    public var defaultAccent: RGBA {
        switch self {
        case .lowerThird, .chapterHeader, .endScreen: return RGBA(0.48, 0.81, 1)
        case .lowerThirdNeon, .webcamNeon, .countUpTimer, .startingSoon: return RGBA(0.22, 0.98, 0.9)
        case .lowerThirdMinimal, .introTitle, .sectionDivider, .quoteCard: return RGBA(1, 0.78, 0.48)
        case .lowerThirdBadge, .webcamNamePlate, .killFeed, .killFeedStack, .clipOfTheWeek,
             .victoryBanner, .punchTitle, .highlightTag: return RGBA(1, 0.8, 0.18)
        case .playerCard, .scoreboard, .roundBanner, .progressBar: return RGBA(0.23, 0.63, 1)
        case .followReminder, .socialHandle, .chatBubble, .followerAlert: return RGBA(0.72, 0.56, 1)
        case .introTitleBold, .countdown321, .webcamCorners, .arrowCallout, .circleCallout:
            return RGBA(0.79, 1, 0.28)
        case .countdown, .facecamFrame: return RGBA(1, 0.38, 0.16)
        case .subscribeButton, .liveBadge: return .white
        default: return RGBA(1, 0.24, 0.33)
        }
    }

    public var defaultSecondary: RGBA {
        switch self {
        case .subscribeButton, .liveBadge: return RGBA(0.85, 0.05, 0.1)
        case .scoreboard, .killFeed, .killFeedStack: return RGBA(1, 0.32, 0.4)
        case .lowerThirdNeon, .webcamNeon, .startingSoon: return RGBA(0.76, 0.35, 1)
        case .victoryBanner, .punchTitle, .emojiReaction: return RGBA(1, 0.27, 0.15)
        case .introTitle, .sectionDivider, .lowerThirdMinimal: return RGBA(1, 0.95, 0.86)
        default: return RGBA(0.045, 0.067, 0.11, 0.94)
        }
    }
}

/// What a template is for, to group them.
public enum TemplateCategory: String, Codable, CaseIterable, Sendable {
    case lowerThirds, social, gaming, timers, badges, titles, frames, callouts

    public var title: String {
        switch self {
        case .lowerThirds: return "Lower thirds"
        case .social: return "Social"
        case .gaming: return "Gaming"
        case .timers: return "Timers"
        case .badges: return "Badges and alerts"
        case .titles: return "Titles"
        case .frames: return "Frames and screens"
        case .callouts: return "Callouts"
        }
    }
}

/// The shape of frame a template is laid out for.
public enum TemplateAspect: String, Codable, CaseIterable, Sendable {
    /// 16:9 and other wide frames.
    case landscape
    /// 9:16 and other tall frames (Shorts, Reels, TikTok).
    case portrait
    /// 1:1 and frames close to it (4:5, 5:4).
    case square

    /// Width / height.
    public var ratio: Double {
        switch self {
        case .landscape: return 16.0 / 9.0
        case .portrait: return 9.0 / 16.0
        case .square: return 1
        }
    }

    public var title: String {
        switch self {
        case .landscape: return "16:9"
        case .portrait: return "9:16"
        case .square: return "1:1"
        }
    }

    /// The layout a frame of this width / height gets.
    public init(ratio: Double) {
        let r = ratio.isFinite && ratio > 0 ? ratio : 16.0 / 9.0
        if r > 1.3 { self = .landscape } else if r < 0.77 { self = .portrait } else { self = .square }
    }
}

/// Words a template can be given.
public struct TemplateField: Hashable, Sendable, Identifiable {
    /// "text", "detail", or a key of `TemplateOptions.fields`.
    public var id: String
    /// What to call it in a form.
    public var title: String
    /// What it shows when not given (empty: nothing shows).
    public var defaultValue: String
    /// More than a line is expected (a quote).
    public var multiline: Bool

    public init(_ id: String, _ title: String, _ defaultValue: String, multiline: Bool = false) {
        self.id = id; self.title = title; self.defaultValue = defaultValue; self.multiline = multiline
    }
}

/// The words and colours a template is made with.
public struct TemplateOptions: Hashable, Codable, Sendable {
    /// The main words (a name; the killer's name in a kill feed; the facecam's label).
    public var text: String
    /// The second line (a role; the other player in a kill feed).
    public var detail: String
    public var accent: RGBA
    public var fontName: String
    /// The template's second colour (`GraphicTemplate.defaultSecondary` when nil).
    public var secondary: RGBA?
    /// Words for the template's other fields (`GraphicTemplate.fields`), by id. A field not here shows its default.
    public var fields: [String: String]
    /// Decorative backplates only. Frames, clocks, lines and accent artwork stay visible.
    public var showBackground = true
    /// All the parts scale together about the design's anchor. Offsets are fractions of the frame.
    public var scale = 1.0
    public var offsetX = 0.0
    public var offsetY = 0.0
    /// Multipliers for entrances and exits. A clock always runs in real time.
    public var inSpeed = 1.0
    public var outSpeed = 1.0

    public init(text: String = "", detail: String = "", accent: RGBA = RGBA(0.95, 0.2, 0.25),
                fontName: String = "AvenirNext-Heavy", secondary: RGBA? = nil, fields: [String: String] = [:]) {
        self.text = text; self.detail = detail; self.accent = accent; self.fontName = fontName
        self.secondary = secondary; self.fields = fields
    }

    private enum CodingKeys: String, CodingKey {
        case text, detail, accent, fontName, secondary, fields
        case showBackground, scale, offsetX, offsetY, inSpeed, outSpeed
    }

    // Options saved before the second colour and the other fields open as they were.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TemplateOptions()
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        accent = try c.decodeIfPresent(RGBA.self, forKey: .accent) ?? d.accent
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? d.fontName
        secondary = try c.decodeIfPresent(RGBA.self, forKey: .secondary)
        fields = try c.decodeIfPresent([String: String].self, forKey: .fields) ?? [:]
        showBackground = try c.decodeIfPresent(Bool.self, forKey: .showBackground) ?? true
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 1
        offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0
        offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0
        inSpeed = try c.decodeIfPresent(Double.self, forKey: .inSpeed) ?? 1
        outSpeed = try c.decodeIfPresent(Double.self, forKey: .outSpeed) ?? 1
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(detail, forKey: .detail)
        try c.encode(accent, forKey: .accent)
        try c.encode(fontName, forKey: .fontName)
        try c.encodeIfPresent(secondary, forKey: .secondary)
        if !fields.isEmpty { try c.encode(fields, forKey: .fields) }
        if !showBackground { try c.encode(false, forKey: .showBackground) }
        if scale != 1 { try c.encode(scale, forKey: .scale) }
        if offsetX != 0 { try c.encode(offsetX, forKey: .offsetX) }
        if offsetY != 0 { try c.encode(offsetY, forKey: .offsetY) }
        if inSpeed != 1 { try c.encode(inSpeed, forKey: .inSpeed) }
        if outSpeed != 1 { try c.encode(outSpeed, forKey: .outSpeed) }
    }

    /// The words of a field: "text" and "detail" as set, any other from `fields`.
    public subscript(field id: String) -> String? {
        get {
            switch id {
            case "text": return text
            case "detail": return detail
            default: return fields[id]
            }
        }
        set {
            switch id {
            case "text": text = newValue ?? ""
            case "detail": detail = newValue ?? ""
            default: fields[id] = newValue
            }
        }
    }

    /// The words and colours each template shows when none are given.
    public static func defaults(for template: GraphicTemplate) -> TemplateOptions {
        var o = TemplateOptions(accent: template.defaultAccent)
        for field in template.fields { o[field: field.id] = field.defaultValue }
        return o
    }
}

/// One clip of a template, lowest first.
public struct TemplatePart: Hashable, Sendable {
    public var name: String
    /// The words (empty text for shapes alone).
    public var title: TitleContent
    /// nil: a plain title.
    public var graphic: GraphicContent?
    public var transform: ClipTransform
    /// The template field its words come from (`TemplateField.id`); nil for words of the design's own.
    public var field: String? = nil
}

extension RGBA {
    func withAlpha(_ a: Double) -> RGBA { RGBA(red, green, blue, a) }
}

enum TemplateSearch {
    /// Lower case, accents and punctuation off.
    static func normalized(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    static func words(_ s: String) -> [String] {
        normalized(s).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

extension Project {
    /// Puts a template on the timeline at `start` (on frames), each part on a video track of its own above the
    /// lowest one, free there (new tracks are added on top where needed), linked together; with `nest`, nested
    /// into one compound clip. Laid out for the project's frame shape. `duration` nil: the template's own
    /// (`defaultDuration`; to the end of the timeline for a progress bar, timer or camera frame); its moves are
    /// stretched to the length (`GraphicTemplate.parts`). Gives the clips placed, lowest first (the compound clip
    /// alone with `nest`).
    @discardableResult
    public mutating func addTemplate(_ template: GraphicTemplate, options: TemplateOptions? = nil, at start: Time,
                                     duration: Time? = nil, nest: Bool = false) throws -> [UUID] {
        let rate = settings.frameRate
        let begin = max(.zero, rate.snap(start))
        var length = duration ?? template.defaultDuration ?? max(Project.stillDuration, self.duration - begin)
        length = max(rate.frame, rate.floor(length))
        let parts = template.parts(options ?? TemplateOptions.defaults(for: template),
                                   aspect: Double(settings.width) / Double(max(1, settings.height)), duration: length)
        guard !parts.isEmpty else { throw EditError.outOfRange }
        let range = TimeRange(start: begin, duration: length)
        return try transact { p in
            // Never the lowest video track: that is the main picture's.
            var avoid = Set(p.videoTracks.prefix(1).map(\.id))
            var placed: [UUID] = []
            let link = parts.count > 1 ? UUID() : nil
            for part in parts {
                let t = p.freeTrack(.video, over: [range], preferring: [], avoiding: avoid)
                // The next part goes higher, so it is drawn over this one.
                let videos = p.tracks.filter { $0.kind == .video }.map(\.id)
                if let k = videos.firstIndex(of: p.tracks[t].id) { avoid.formUnion(videos[...k]) }
                let words = part.title.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                let item = MediaItem(name: part.name.isEmpty ? (words.isEmpty ? template.title : words) : part.name,
                                     kind: .title, fileName: "", duration: .zero)
                p.media.append(item)
                var clip = Clip(mediaID: item.id, start: begin, duration: length, transform: part.transform,
                                title: part.title.clamped(), linkID: link)
                clip.graphic = part.graphic?.clamped()
                p.tracks[t].clips.append(clip)
                p.tracks[t].clips.sort { $0.start < $1.start }
                placed.append(clip.id)
            }
            if nest, placed.count > 0 {
                return [try p.nest(clipIDs: placed, name: template.title)]
            }
            return placed
        }
    }
}
