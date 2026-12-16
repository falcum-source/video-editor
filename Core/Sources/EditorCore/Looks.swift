import Foundation

/// A colour with transparency, each part 0…1.
public struct RGBA: Hashable, Codable, Sendable {
    public var red: Double, green: Double, blue: Double, alpha: Double
    public init(_ red: Double, _ green: Double, _ blue: Double, _ alpha: Double = 1) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }
    public static let white = RGBA(1, 1, 1), black = RGBA(0, 0, 0), clear = RGBA(0, 0, 0, 0)

    /// Blended `amount` (0…1) of the way towards `other`.
    public func mixed(with other: RGBA, amount: Double) -> RGBA {
        let t = min(max(amount.isFinite ? amount : 0, 0), 1)
        if t == 0 { return self }
        if t == 1 { return other }
        func m(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return RGBA(m(red, other.red), m(green, other.green), m(blue, other.blue), m(alpha, other.alpha))
    }

    func clamped() -> RGBA {
        func c(_ v: Double) -> Double { v.isFinite ? min(max(v, 0), 1) : 0 }
        return RGBA(c(red), c(green), c(blue), c(alpha))
    }
}

/// A clip's colour correction. The identity changes nothing.
public struct ColorAdjustment: Hashable, Codable, Sendable {
    /// Stops of light, −3…3.
    public var exposure: Double = 0
    /// 0…2, 1 unchanged.
    public var contrast: Double = 1
    /// 0 (grey)…2, 1 unchanged.
    public var saturation: Double = 1
    /// −1 (cooler, bluer)…1 (warmer).
    public var temperature: Double = 0
    /// −1 (greener)…1 (more magenta).
    public var tint: Double = 0
    /// A creative look (a `.cube` table or a built-in look), applied after the basic correction; nil for none.
    public var lut: LUTReference? = nil
    /// Lumetri-style grading after the look: curves, colour wheels, HSL secondary (ColorGrade.swift).
    public var grade: ColorGrade = .identity
    /// Keyframes of the numbers that are animated (ColorKeyframes.swift), in source time; none is an empty list.
    public var keyframes: [ColorParameter: [Keyframe]] = [:]

    public init(exposure: Double = 0, contrast: Double = 1, saturation: Double = 1, temperature: Double = 0,
                tint: Double = 0, lut: LUTReference? = nil, grade: ColorGrade = .identity,
                keyframes: [ColorParameter: [Keyframe]] = [:]) {
        self.keyframes = keyframes
        self.exposure = exposure; self.contrast = contrast; self.saturation = saturation
        self.temperature = temperature; self.tint = tint; self.lut = lut; self.grade = grade
    }
    public static let identity = ColorAdjustment()
    public var isIdentity: Bool { self == .identity }
    /// Only the basic correction (exposure … tint) is set.
    public var isBasicOnly: Bool { lut == nil && grade.isIdentity }

    // Files saved before looks and grading have neither; files saved with them leave out what isn't set.
    private enum CodingKeys: String, CodingKey { case exposure, contrast, saturation, temperature, tint, lut, grade, keyframes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        lut = try c.decodeIfPresent(LUTReference.self, forKey: .lut)
        grade = try c.decodeIfPresent(ColorGrade.self, forKey: .grade) ?? .identity
        // By name; a number this version doesn't know (from a newer app) is dropped.
        let named = try c.decodeIfPresent([String: [Keyframe]].self, forKey: .keyframes) ?? [:]
        for (name, keys) in named { if let p = ColorParameter(rawValue: name) { keyframes[p] = keys } }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(exposure, forKey: .exposure)
        try c.encode(contrast, forKey: .contrast)
        try c.encode(saturation, forKey: .saturation)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(tint, forKey: .tint)
        try c.encodeIfPresent(lut, forKey: .lut)
        if grade != .identity { try c.encode(grade, forKey: .grade) }
        if !keyframes.isEmpty {
            try c.encode(Dictionary(uniqueKeysWithValues: keyframes.map { ($0.key.rawValue, $0.value) }), forKey: .keyframes)
        }
    }

    func clamped() -> ColorAdjustment {
        func c(_ v: Double, _ low: Double, _ high: Double, _ normal: Double) -> Double {
            v.isFinite ? min(max(v, low), high) : normal
        }
        return ColorAdjustment(exposure: c(exposure, -3, 3, 0), contrast: c(contrast, 0, 2, 1),
                               saturation: c(saturation, 0, 2, 1), temperature: c(temperature, -1, 1, 0),
                               tint: c(tint, -1, 1, 0), lut: lut?.clamped(), grade: grade.clamped(),
                               keyframes: ColorAdjustment.clampedKeyframes(keyframes))
    }
}

public enum TransitionKind: String, Codable, CaseIterable, Sendable {
    case crossDissolve, dipToBlack, dipToWhite, wipeLeft, wipeRight
    // Gaming and short-form transitions (their names and looks: GamingTransitions.swift). Directions are the way
    // the pictures move.
    case zoomIn, zoomOut, spin, glitch, flash, lightLeak, lumaFade
    case whipPanLeft, whipPanRight, whipPanUp, whipPanDown
    case slideLeft, slideRight, slideUp, slideDown
    case pushLeft, pushRight, pushUp, pushDown

    public var title: String {
        switch self {
        case .crossDissolve: return "Cross dissolve"
        case .dipToBlack: return "Dip to black"
        case .dipToWhite: return "Dip to white"
        case .wipeLeft: return "Wipe left"
        case .wipeRight: return "Wipe right"
        default: return gamingTitle ?? rawValue
        }
    }

    // A name this version doesn't know (saved by a newer one) opens as a cross dissolve.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TransitionKind(rawValue: raw) ?? .crossDissolve
    }
}

/// How a clip takes over from the one before it. The change is centred on the cut: half of it before, half after.
/// Where a file has no more picture past a clip's end (or before its start), its edge frame is held.
public struct Transition: Hashable, Codable, Sendable {
    public var kind: TransitionKind
    public var duration: Time
    /// How the change speeds up and slows down over its length (`kind.defaultEasing` unless set).
    public var easing: Easing
    public init(kind: TransitionKind = .crossDissolve, duration: Time = Time(seconds: 1), easing: Easing? = nil) {
        self.kind = kind; self.duration = duration; self.easing = (easing ?? kind.defaultEasing).normalized
    }

    // Saved so that versions without the newer kinds (and the Windows app) still open the project: `kind` holds
    // one they know (`kind.olderKind`) and `style` the real one, which they skip. The easing is only written when
    // it isn't the kind's own, so transitions made before look the same in the file as they did.
    private enum CodingKeys: String, CodingKey { case kind, style, duration, easing }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let older = try c.decode(TransitionKind.self, forKey: .kind)
        // A style this version doesn't know falls back to `kind`.
        let style = (try? c.decodeIfPresent(String.self, forKey: .style)).flatMap { $0 }.flatMap(TransitionKind.init(rawValue:))
        kind = style ?? older
        duration = try c.decode(Time.self, forKey: .duration)
        easing = ((try? c.decodeIfPresent(Easing.self, forKey: .easing)).flatMap { $0 } ?? kind.defaultEasing).normalized
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind.olderKind, forKey: .kind)
        if kind.olderKind != kind { try c.encode(kind.rawValue, forKey: .style) }
        try c.encode(duration, forKey: .duration)
        if easing != kind.defaultEasing { try c.encode(easing, forKey: .easing) }
    }
}

public enum TextAlignment: String, Codable, CaseIterable, Sendable { case leading, center, trailing }

/// The words of a title and how they look. Sizes are fractions of the frame's height, so a title looks the same in
/// any project size; outline, shadow and offsets are fractions of the letters' size, so they grow with the text.
public struct TitleContent: Hashable, Codable, Sendable {
    public var text: String
    /// A font's PostScript name; when the device lacks it, the system font is used (`TitleFont.choices` lists some).
    public var fontName: String
    /// The letters' height, as a fraction of the frame's height.
    public var size: Double
    public var color: RGBA
    public var alignment: TextAlignment
    /// The colour of the box behind the text; `.clear` for none. Its shape is `backgroundStyle`.
    public var background: RGBA
    /// The shape of the box behind the text.
    public var backgroundStyle: TitleBackgroundStyle
    /// A line around every letter; nil for none.
    public var outline: RGBA?
    /// The outline's thickness, as a fraction of the letters' size (0…0.5).
    public var outlineWidth: Double
    /// A soft shadow under the letters; nil for none.
    public var shadow: RGBA?
    /// How soft the shadow is (its blur), as a fraction of the letters' size (0…2).
    public var shadowRadius: Double
    /// How far the shadow falls, as fractions of the letters' size (−1…1), right and down.
    public var shadowOffsetX: Double
    public var shadowOffsetY: Double
    /// Shown in capitals (the words themselves are kept as typed).
    public var uppercase: Bool
    /// The colour of the word being said (see `TitleFrameState`); nil keeps every word in `color`.
    public var highlight: RGBA?
    /// A box behind the word being said; nil for none.
    public var highlightBackground: RGBA?
    /// The colour of emphasised words (`TitleWord.emphasis`, or typed with "!" or in capitals); nil for none. They
    /// are also drawn a little bigger.
    public var emphasisColor: RGBA?
    /// How the title comes in and goes out.
    public var animation: TitleAnimation
    /// When each word is said, for word-by-word styles and the highlight. Optional: when empty, or when the text no
    /// longer has as many words (it was edited), the words are spread evenly over the clip.
    public var words: [TitleWord]
    /// A solid offset copy of the letters behind them, which makes them look thick and 3D; nil for none.
    public var extrude: RGBA?
    /// How far the extrusion falls, as fractions of the letters' size (−1…1), right and down.
    public var extrudeOffsetX: Double
    public var extrudeOffsetY: Double
    /// A soft glow around the letters (and their outline); nil for none.
    public var glow: RGBA?
    /// How far the glow spreads, as a fraction of the letters' size (0…2).
    public var glowRadius: Double

    public init(text: String = "Title", fontName: String = "HelveticaNeue-Bold", size: Double = 0.08,
                color: RGBA = .white, alignment: TextAlignment = .center, background: RGBA = .clear,
                backgroundStyle: TitleBackgroundStyle = .box, outline: RGBA? = nil, outlineWidth: Double = 0.08,
                shadow: RGBA? = nil, shadowRadius: Double = 0.15, shadowOffsetX: Double = 0,
                shadowOffsetY: Double = 0.06, uppercase: Bool = false, highlight: RGBA? = nil,
                highlightBackground: RGBA? = nil, emphasisColor: RGBA? = nil, animation: TitleAnimation = .none, words: [TitleWord] = [],
                extrude: RGBA? = nil, extrudeOffsetX: Double = 0.05, extrudeOffsetY: Double = 0.05, glow: RGBA? = nil,
                glowRadius: Double = 0.25) {
        self.text = text; self.fontName = fontName; self.size = size; self.color = color
        self.alignment = alignment; self.background = background; self.backgroundStyle = backgroundStyle
        self.outline = outline; self.outlineWidth = outlineWidth
        self.shadow = shadow; self.shadowRadius = shadowRadius
        self.shadowOffsetX = shadowOffsetX; self.shadowOffsetY = shadowOffsetY
        self.uppercase = uppercase; self.highlight = highlight; self.highlightBackground = highlightBackground
        self.emphasisColor = emphasisColor
        self.animation = animation; self.words = words
        self.extrude = extrude; self.extrudeOffsetX = extrudeOffsetX; self.extrudeOffsetY = extrudeOffsetY
        self.glow = glow; self.glowRadius = glowRadius
    }

    // Titles saved before styles and animation open looking as they did.
    private enum CodingKeys: String, CodingKey {
        case text, fontName, size, color, alignment, background
        case backgroundStyle, outline, outlineWidth, shadow, shadowRadius, shadowOffsetX, shadowOffsetY
        case uppercase, highlight, highlightBackground, emphasisColor, animation, words
        case extrude, extrudeOffsetX, extrudeOffsetY, glow, glowRadius
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TitleContent()
        text = try c.decode(String.self, forKey: .text)
        fontName = try c.decode(String.self, forKey: .fontName)
        size = try c.decode(Double.self, forKey: .size)
        color = try c.decode(RGBA.self, forKey: .color)
        alignment = try c.decode(TextAlignment.self, forKey: .alignment)
        background = try c.decode(RGBA.self, forKey: .background)
        backgroundStyle = try c.decodeIfPresent(TitleBackgroundStyle.self, forKey: .backgroundStyle) ?? d.backgroundStyle
        outline = try c.decodeIfPresent(RGBA.self, forKey: .outline)
        outlineWidth = try c.decodeIfPresent(Double.self, forKey: .outlineWidth) ?? d.outlineWidth
        shadow = try c.decodeIfPresent(RGBA.self, forKey: .shadow)
        shadowRadius = try c.decodeIfPresent(Double.self, forKey: .shadowRadius) ?? d.shadowRadius
        shadowOffsetX = try c.decodeIfPresent(Double.self, forKey: .shadowOffsetX) ?? d.shadowOffsetX
        shadowOffsetY = try c.decodeIfPresent(Double.self, forKey: .shadowOffsetY) ?? d.shadowOffsetY
        uppercase = try c.decodeIfPresent(Bool.self, forKey: .uppercase) ?? false
        highlight = try c.decodeIfPresent(RGBA.self, forKey: .highlight)
        highlightBackground = try c.decodeIfPresent(RGBA.self, forKey: .highlightBackground)
        emphasisColor = try c.decodeIfPresent(RGBA.self, forKey: .emphasisColor)
        animation = try c.decodeIfPresent(TitleAnimation.self, forKey: .animation) ?? .none
        words = try c.decodeIfPresent([TitleWord].self, forKey: .words) ?? []
        extrude = try c.decodeIfPresent(RGBA.self, forKey: .extrude)
        extrudeOffsetX = try c.decodeIfPresent(Double.self, forKey: .extrudeOffsetX) ?? d.extrudeOffsetX
        extrudeOffsetY = try c.decodeIfPresent(Double.self, forKey: .extrudeOffsetY) ?? d.extrudeOffsetY
        glow = try c.decodeIfPresent(RGBA.self, forKey: .glow)
        glowRadius = try c.decodeIfPresent(Double.self, forKey: .glowRadius) ?? d.glowRadius
    }

    /// The text as drawn: in capitals when `uppercase` is on.
    public var displayText: String { uppercase ? text.uppercased() : text }

    /// This title's words and timing with another title's look (font, colours, outline, shadow, box, animation).
    public func withLook(of look: TitleContent) -> TitleContent {
        var out = look
        out.text = text
        out.words = words
        return out
    }

    func clamped() -> TitleContent {
        func c(_ v: Double, _ low: Double, _ high: Double, _ normal: Double) -> Double {
            v.isFinite ? min(max(v, low), high) : normal
        }
        var t = self
        t.size = c(size, 0.01, 1, 0.08)
        t.color = color.clamped()
        t.background = background.clamped()
        t.outline = outline?.clamped()
        t.outlineWidth = c(outlineWidth, 0, 0.5, 0.08)
        t.shadow = shadow?.clamped()
        t.shadowRadius = c(shadowRadius, 0, 2, 0.15)
        t.shadowOffsetX = c(shadowOffsetX, -1, 1, 0)
        t.shadowOffsetY = c(shadowOffsetY, -1, 1, 0.06)
        t.highlight = highlight?.clamped()
        t.highlightBackground = highlightBackground?.clamped()
        t.emphasisColor = emphasisColor?.clamped()
        t.extrude = extrude?.clamped()
        t.extrudeOffsetX = c(extrudeOffsetX, -1, 1, 0.05)
        t.extrudeOffsetY = c(extrudeOffsetY, -1, 1, 0.05)
        t.glow = glow?.clamped()
        t.glowRadius = c(glowRadius, 0, 2, 0.25)
        t.animation = animation.clamped()
        t.words = words.map { w in
            TitleWord(text: w.text, start: max(.zero, w.start), duration: max(.zero, w.duration), emphasis: w.emphasis,
                      speaker: w.speaker)
        }
        return t
    }
}

/// The shape of the box behind a title.
public enum TitleBackgroundStyle: String, Codable, CaseIterable, Sendable {
    /// No box, whatever its colour.
    case none
    /// One box with slightly rounded corners around all the lines.
    case box
    /// A rounded pill behind each line.
    case pill

    public var title: String {
        switch self {
        case .none: return "None"
        case .box: return "Box"
        case .pill: return "Pill"
        }
    }
}

/// A font offered for titles: its name to show and its PostScript name (`TitleContent.fontName`).
public struct TitleFont: Hashable, Sendable, Identifiable {
    public var name: String
    public var postScriptName: String
    public var id: String { postScriptName }
    public init(name: String, postScriptName: String) { self.name = name; self.postScriptName = postScriptName }

    /// Fonts every iPhone and iPad has.
    public static let choices: [TitleFont] = [
        TitleFont(name: "Helvetica Bold", postScriptName: "HelveticaNeue-Bold"),
        TitleFont(name: "Avenir Heavy", postScriptName: "AvenirNext-Heavy"),
        TitleFont(name: "Avenir", postScriptName: "AvenirNext-DemiBold"),
        TitleFont(name: "Futura Condensed", postScriptName: "Futura-CondensedExtraBold"),
        TitleFont(name: "Futura", postScriptName: "Futura-Medium"),
        TitleFont(name: "Gill Sans", postScriptName: "GillSans-SemiBold"),
        TitleFont(name: "Georgia", postScriptName: "Georgia-Bold"),
        TitleFont(name: "Typewriter", postScriptName: "AmericanTypewriter-Bold"),
        TitleFont(name: "Mono", postScriptName: "Menlo-Bold"),
        TitleFont(name: "Marker", postScriptName: "MarkerFelt-Wide"),
        TitleFont(name: "Chalkboard", postScriptName: "ChalkboardSE-Bold"),
        TitleFont(name: "Rounded", postScriptName: "ArialRoundedMTBold"),
    ]
}

public enum MarkerColor: String, Codable, CaseIterable, Sendable { case red, orange, yellow, green, blue, purple }

public struct Marker: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var time: Time
    public var name: String
    public var color: MarkerColor
    public init(id: UUID = UUID(), time: Time, name: String = "", color: MarkerColor = .blue) {
        self.id = id; self.time = time; self.name = name; self.color = color
    }
}

/// A transition as it is actually played: where it happens, between which two clips of a track.
public struct PlayedTransition: Hashable, Sendable {
    public var kind: TransitionKind
    /// How the change speeds up and slows down (`easedProgress`).
    public var easing: Easing = .linear
    /// The clip going out and the one coming in (the later one, which holds the transition).
    public var outgoing: Clip
    public var incoming: Clip
    /// The stretch of the timeline the change takes: centred on the cut.
    public var window: TimeRange
    public var trackIndex: Int

    /// How far along the change is at a time in the window, 0…1.
    public func progress(at time: Time) -> Double {
        guard window.duration > .zero else { return 1 }
        return min(max(Double((time - window.start).flicks) / Double(window.duration.flicks), 0), 1)
    }

    /// `progress` through the transition's easing, 0…1.
    public func easedProgress(at time: Time) -> Double { TransitionKind.ease(progress(at: time), easing) }
}

extension Project {
    public enum LookError: Error, Equatable { case nothingBefore, notATitle }

    /// Fades never longer than the clip, both on frames.
    mutating func clampFades(_ clip: inout Clip) {
        let rate = settings.frameRate
        clip.fadeIn = rate.floor(clip.fadeIn.clamped(.zero, clip.duration))
        clip.fadeOut = rate.floor(clip.fadeOut.clamped(.zero, clip.duration))
        if clip.fadeIn + clip.fadeOut > clip.duration { clip.fadeOut = clip.duration - clip.fadeIn }
    }

    /// The transitions of one track that actually play: a clip's `transitionIn` counts when the clip before it on
    /// its track ends exactly where it starts. Never longer than either clip, at least one frame, and never
    /// overlapping each other: each window starts at or after the one before ends.
    public func playedTransitions(trackIndex t: Int) -> [PlayedTransition] {
        guard tracks.indices.contains(t) else { return [] }
        let clips = tracks[t].clips
        let rate = settings.frameRate
        var out: [PlayedTransition] = []
        for i in clips.indices.dropFirst() {
            guard clips[i].isEnabled, clips[i - 1].isEnabled, let transition = clips[i].transitionIn,
                  clips[i - 1].end == clips[i].start else { continue }
            // Never reaching back into the transition before (a short clip between two long transitions):
            // the half before the cut fits between that one's end and the cut.
            let free = clips[i].start - max(clips[i - 1].start, out.last?.window.end ?? .zero)
            var d = rate.floor(min(transition.duration, clips[i - 1].duration, clips[i].duration,
                                   Time(flicks: free.flicks * 2 + 1)))
            while d > .zero, rate.floor(Time(flicks: d.flicks / 2)) > free { d -= rate.frame }
            guard d >= rate.frame else { continue }
            let start = clips[i].start - rate.floor(Time(flicks: d.flicks / 2))
            out.append(PlayedTransition(kind: transition.kind, easing: transition.easing, outgoing: clips[i - 1], incoming: clips[i],
                                        window: TimeRange(start: start, duration: d), trackIndex: t))
        }
        return out
    }

    /// Gives a clip a transition from the clip right before it on its track, or takes it away (nil). The two must
    /// touch. The length is kept within both clips.
    public mutating func setTransition(_ clipID: UUID, _ transition: Transition?) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard var transition else { tracks[at.track].clips[at.clip].transitionIn = nil; return }
        guard at.clip > 0 else { throw LookError.nothingBefore }
        let before = tracks[at.track].clips[at.clip - 1], clip = tracks[at.track].clips[at.clip]
        guard before.end == clip.start else { throw LookError.nothingBefore }
        let rate = settings.frameRate
        transition.duration = max(rate.frame, rate.floor(min(transition.duration, before.duration, clip.duration)))
        transition.easing = transition.easing.normalized
        tracks[at.track].clips[at.clip].transitionIn = transition
    }

    /// Puts a title on a video track. It is a clip like any other: moved, trimmed and cut the same way.
    @discardableResult
    public mutating func insertTitle(_ content: TitleContent, inTrack trackID: UUID, at start: Time,
                                     duration: Time = Project.stillDuration, mode: PlaceMode = .nearestFree) throws -> Clip {
        let t = try trackIndex(trackID)
        guard tracks[t].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let content = content.clamped()
        let words = content.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let item = MediaItem(name: words.isEmpty ? "Title" : String(words.prefix(40)), kind: .title, fileName: "",
                             duration: .zero)
        media.append(item)
        let length = max(frame, settings.frameRate.floor(duration))
        var clip = Clip(mediaID: item.id, start: start, duration: length, title: content)
        if case .overwrite = mode {
            let snapped = max(.zero, settings.frameRate.snap(start))
            // A sorted title track ending here has nothing to carve or
            // unlink. Avoid copying and sorting every earlier caption.
            if (tracks[t].clips.last?.end ?? .zero) <= snapped {
                clip.start = snapped
                tracks[t].clips.append(clip)
                return clip
            }
        }
        return place(clip, track: t, mode: mode)
    }

    /// Changes the words or look of a title clip.
    public mutating func setTitle(_ clipID: UUID, _ content: TitleContent) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard let item = mediaItem(tracks[at.track].clips[at.clip].mediaID), item.kind == .title else {
            throw LookError.notATitle
        }
        let content = content.clamped()
        tracks[at.track].clips[at.clip].title = content
        let words = content.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if let m = media.firstIndex(where: { $0.id == item.id }) {
            media[m].name = words.isEmpty ? "Title" : String(words.prefix(40))
        }
    }

    // MARK: Markers

    @discardableResult
    public mutating func addMarker(at time: Time, name: String = "", color: MarkerColor = .blue) -> Marker {
        let marker = Marker(time: max(.zero, settings.frameRate.snap(time)), name: name, color: color)
        markers.append(marker)
        markers.sort { $0.time < $1.time }
        return marker
    }

    public mutating func updateMarker(_ id: UUID, _ change: (inout Marker) -> Void) {
        guard let i = markers.firstIndex(where: { $0.id == id }) else { return }
        var marker = markers[i]
        change(&marker)
        marker.id = id
        marker.time = max(.zero, settings.frameRate.snap(marker.time))
        markers[i] = marker
        markers.sort { $0.time < $1.time }
    }

    public mutating func removeMarker(_ id: UUID) { markers.removeAll { $0.id == id } }

    /// The first marker after a time (for "next marker").
    public func marker(after time: Time) -> Marker? { markers.first { $0.time > time } }
    /// The last marker before a time.
    public func marker(before time: Time) -> Marker? { markers.last { $0.time < time } }
}
