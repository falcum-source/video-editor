import Foundation

// Paste Attributes and Remove Attributes, as in Premiere (⌥⌘V): some of one clip's settings onto other clips, or
// back to their defaults. Keyframes keep their place in the clip (a keyframe one second into the copied clip is one
// second into each clip it goes on), whatever part of its media each clip plays.

/// The kinds of clip settings Paste Attributes and Remove Attributes work on.
public struct ClipAttributes: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Position, scale and rotation, with their keyframes (the fit mode stays the clip's own).
    public static let motion = ClipAttributes(rawValue: 1 << 0)
    /// Opacity with its keyframes, and the blend mode.
    public static let opacity = ClipAttributes(rawValue: 1 << 1)
    /// The effects on the picture, in order, with their keyframes.
    public static let effects = ClipAttributes(rawValue: 1 << 2)
    /// The basic correction, the look (LUT) and the grade.
    public static let color = ClipAttributes(rawValue: 1 << 3)
    /// Speed, speed ramp and reverse (and slow-motion quality on pictures). The length follows, as for any speed
    /// change: later clips make room.
    public static let speed = ClipAttributes(rawValue: 1 << 4)
    /// The sound's level with its keyframes.
    public static let volume = ClipAttributes(rawValue: 1 << 5)
    /// The effects on the sound, in order, with their keyframes.
    public static let audioEffects = ClipAttributes(rawValue: 1 << 6)
    /// The masks, with their keyframes.
    public static let masks = ClipAttributes(rawValue: 1 << 7)
    /// A title's look (font, colours, outline, shadow, box, animation), not its words.
    public static let titleStyle = ClipAttributes(rawValue: 1 << 8)
    /// The fade in and fade out.
    public static let fades = ClipAttributes(rawValue: 1 << 9)

    public static let all: ClipAttributes = [.motion, .opacity, .effects, .color, .speed, .volume, .audioEffects,
                                             .masks, .titleStyle, .fades]

    /// Each kind on its own, in the order a dialog lists them, with its name.
    public static let named: [(attribute: ClipAttributes, title: String)] = [
        (.motion, "Motion"), (.opacity, "Opacity and Blend Mode"), (.effects, "Effects"), (.color, "Colour"),
        (.masks, "Masks"), (.speed, "Speed and Time Remapping"), (.volume, "Volume"),
        (.audioEffects, "Audio Effects"), (.titleStyle, "Title Style"), (.fades, "Fades"),
    ]

    /// The names an action's argument uses ("motion, effects", "all"), by attribute.
    public static let byName: [String: ClipAttributes] = [
        "motion": .motion, "opacity": .opacity, "effects": .effects, "color": .color, "colour": .color,
        "speed": .speed, "volume": .volume, "audioEffects": .audioEffects, "masks": .masks,
        "titleStyle": .titleStyle, "fades": .fades, "all": .all,
    ]

    /// From a list of names separated by commas or spaces (case ignored); nil when a name isn't known or none is
    /// given.
    public init?(list: String) {
        let known = Dictionary(uniqueKeysWithValues: ClipAttributes.byName.map { ($0.key.lowercased(), $0.value) })
        let words = list.split(whereSeparator: { $0 == "," || $0 == " " }).map { $0.lowercased() }
        guard !words.isEmpty else { return nil }
        var out: ClipAttributes = []
        for word in words {
            guard let a = known[word] else { return nil }
            out.formUnion(a)
        }
        self = out
    }

    /// The ones that belong to the picture (a sound clip has none of them).
    public static let picture: ClipAttributes = [.motion, .opacity, .effects, .color, .masks, .titleStyle]
    /// The ones that belong to the sound.
    public static let sound: ClipAttributes = [.volume, .audioEffects]
}

extension ClipClipboard {
    /// The attributes of the clipboard's attribute clip that aren't at their defaults: what Paste Attributes has
    /// to offer (for ticking a dialog's boxes).
    public var attributesSet: ClipAttributes {
        guard let source = attributeSource else { return [] }
        var out = Project.attributesSet(on: source.picture, sound: source.sound)
        // A sound clip on its own has no picture settings to give.
        if isSound(source.picture.id) { out.subtract(.picture) }
        return out
    }
}

extension Project {
    /// The attributes of a clip that aren't at their defaults: what Paste Attributes has to offer from it (for
    /// ticking the boxes of a dialog). For a picture whose sound is a linked clip, the sound's come from that clip.
    public func attributesSet(on clipID: UUID) -> ClipAttributes {
        guard let clip = clip(clipID) else { return [] }
        let sound = linkedSound(of: clip) ?? clip
        return Project.attributesSet(on: clip, sound: sound)
    }

    static func attributesSet(on clip: Clip, sound: Clip) -> ClipAttributes {
        var out: ClipAttributes = []
        let k = clip.keyframes
        let t = clip.transform
        if t.x != 0 || t.y != 0 || t.scale != 1 || t.rotation != 0 || !k.x.isEmpty || !k.y.isEmpty || !k.scale.isEmpty
            || !k.rotation.isEmpty { out.insert(.motion) }
        if clip.opacity != 1 || !k.opacity.isEmpty || clip.blendMode != .normal { out.insert(.opacity) }
        if !clip.effects.isEmpty { out.insert(.effects) }
        if !clip.color.isIdentity { out.insert(.color) }
        if clip.speed != 1 || clip.speedRamp != nil || clip.reversed { out.insert(.speed) }
        if sound.volume != 1 || !sound.keyframes.volume.isEmpty { out.insert(.volume) }
        if !sound.audioEffects.isEmpty { out.insert(.audioEffects) }
        if !clip.masks.isEmpty { out.insert(.masks) }
        if let title = clip.title, title.withLook(of: TitleContent(text: title.text)) != title { out.insert(.titleStyle) }
        if clip.fadeIn > .zero || clip.fadeOut > .zero { out.insert(.fades) }
        return out
    }

    /// The attributes a clip can take: picture ones on a video track, sound ones where its sound is played (on a
    /// picture whose sound is a linked clip, they go on that clip), speed on clips that play a piece of a file,
    /// title style on titles.
    public func attributesApplicable(to clipID: UUID) -> ClipAttributes {
        guard let at = locate(clipID) else { return [] }
        let clip = tracks[at.track].clips[at.clip]
        var out: ClipAttributes = [.fades]
        if tracks[at.track].kind == .video {
            out.formUnion([.motion, .opacity, .effects, .color, .masks])
            if clip.title != nil { out.insert(.titleStyle) }
        }
        if tracks[at.track].kind == .audio || playsOwnSound(clip) { out.formUnion(.sound) }
        if sourceLength(of: clip) != nil { out.insert(.speed) }
        return out
    }

    // MARK: Paste attributes

    /// Puts some attributes of the clipboard's attribute clip (`ClipClipboard.attributeSource`: the clip copied
    /// first, its sound from its linked sound clip when that was copied) on clips: each with the clips linked and
    /// grouped with it, each taking what it can (`attributesApplicable`). Effects and masks get new ids and replace
    /// the clip's own. One edit: refused as a whole (`trackLocked`) when a clip is on a locked track.
    public mutating func pasteAttributes(_ attributes: ClipAttributes, from board: ClipClipboard, to clipIDs: [UUID]) throws {
        guard let source = board.attributeSource else { throw EditError.nothingToPaste }
        try pasteAttributes(attributes, from: source.picture, sound: source.sound, to: clipIDs)
    }

    /// The same with the attribute clip given (from this project or another one); `sound` is the clip whose sound
    /// settings to take (the clip itself when nil).
    public mutating func pasteAttributes(_ attributes: ClipAttributes, from source: Clip, sound: Clip? = nil,
                                         to clipIDs: [UUID]) throws {
        try changeAttributes(of: clipIDs) { p, id in p.pasteNow(attributes, from: source, sound: sound ?? source, to: id) }
    }

    /// Puts some attributes of clips back to their defaults (Premiere's Remove Attributes): no motion, full
    /// opacity and normal blend, no effects, masks or audio effects, no colour correction, normal speed forwards,
    /// full volume, a plain title look, no fades. Each clip with its linked and grouped clips; one edit.
    public mutating func removeAttributes(_ attributes: ClipAttributes, from clipIDs: [UUID]) throws {
        let plain = Clip(mediaID: UUID(), start: .zero, duration: frame)
        try changeAttributes(of: clipIDs) { p, id in p.pasteNow(attributes, from: plain, sound: plain, to: id) }
    }

    private mutating func changeAttributes(of clipIDs: [UUID], _ change: (inout Project, UUID) -> Void) throws {
        for id in clipIDs { _ = try located(id) }
        let ids = selectionClosure(clipIDs)
        guard !ids.contains(where: { id in locate(id).map { tracks[$0.track].locked } ?? true }) else {
            throw EditError.trackLocked
        }
        var next = self
        for id in ids { change(&next, id) }
        self = next
    }

    /// One clip takes the attributes it can from `source` (its sound ones from `sound`).
    private mutating func pasteNow(_ attributes: ClipAttributes, from source: Clip, sound: Clip, to clipID: UUID) {
        let wanted = attributes.intersection(attributesApplicable(to: clipID))
        guard !wanted.isEmpty else { return }

        // Speed first: it changes the clip's length, which the keyframes below are placed on. A clip that can't
        // take it (its media too short for the ramp) keeps its own.
        if wanted.contains(.speed), let clip = clip(clipID), clip.speed != source.speed || clip.speedRamp != source.speedRamp
            || clip.reversed != source.reversed {
            var copy = self
            if (try? copy.retime(clipID, { c in
                c.speed = min(max(source.speed, Project.speedRange.lowerBound), Project.speedRange.upperBound)
                c.speedRamp = source.speedRamp
                c.reversed = source.reversed
            })) != nil { self = copy }
        }
        guard let at = locate(clipID) else { return }
        var clip = tracks[at.track].clips[at.clip]
        if wanted.contains(.speed), tracks[at.track].kind == .video { clip.slowMotionQuality = source.slowMotionQuality }

        let timing = clip   // the settings below don't change where it plays its media
        func moved(_ keys: [Keyframe], from from: Clip) -> [Keyframe] { Project.retimed(keys, from: from, to: timing) }
        if wanted.contains(.motion) {
            clip.transform.x = source.transform.x
            clip.transform.y = source.transform.y
            clip.transform.scale = source.transform.scale
            clip.transform.rotation = source.transform.rotation
            for p in [ClipProperty.x, .y, .scale, .rotation] { clip.keyframes[p] = moved(source.keyframes[p], from: source) }
        }
        if wanted.contains(.opacity) {
            clip.opacity = source.opacity
            clip.keyframes.opacity = moved(source.keyframes.opacity, from: source)
            clip.blendMode = source.blendMode
        }
        if wanted.contains(.effects) {
            clip.effects = source.effects.map { effect in
                var e = effect
                e.id = UUID()
                for key in e.parameters.keys { e.parameters[key]?.keyframes = moved(effect.parameters[key]?.keyframes ?? [], from: source) }
                return e
            }
        }
        if wanted.contains(.color) {
            clip.color = source.color
            if let keys = source.color.lut?.intensityKeyframes { clip.color.lut?.intensityKeyframes = moved(keys, from: source) }
            clip.color.keyframes = source.color.keyframes.mapValues { moved($0, from: source) }
        }
        if wanted.contains(.masks) {
            clip.masks = source.masks.map { mask in
                var m = mask
                m.id = UUID()
                for p in MaskParameter.allCases { m[p].keyframes = moved(mask[p].keyframes, from: source) }
                return m
            }
        }
        if wanted.contains(.volume) {
            clip.volume = sound.volume
            clip.keyframes.volume = moved(sound.keyframes.volume, from: sound)
        }
        if wanted.contains(.audioEffects) {
            clip.audioEffects = sound.audioEffects.map { effect in
                var e = effect
                e.id = UUID()
                for key in e.parameters.keys { e.parameters[key]?.keyframes = moved(effect.parameters[key]?.keyframes ?? [], from: sound) }
                return e
            }
        }
        if wanted.contains(.titleStyle), let title = clip.title {
            clip.title = title.withLook(of: source.title ?? TitleContent(text: title.text)).clamped()
        }
        if wanted.contains(.fades) {
            clip.fadeIn = source.fadeIn
            clip.fadeOut = source.fadeOut
            clampFades(&clip)
        }
        tracks[at.track].clips[at.clip] = clip
    }

    /// Keyframes of one clip (in its media's time) moved onto another so each stays as far into the clip as it
    /// was; sorted, with no time twice.
    static func retimed(_ keys: [Keyframe], from source: Clip, to target: Clip) -> [Keyframe] {
        guard !keys.isEmpty else { return [] }
        if source.sourceStart == target.sourceStart, source.speed == target.speed, source.speedRamp == target.speedRamp,
           source.reversed == target.reversed, source.freeze == target.freeze { return keys }
        var out: [Keyframe] = []
        for key in keys {
            let into = source.timelineTime(atSource: key.time) - source.start
            var k = key
            k.time = target.sourceTime(at: target.start + into)
            out.append(k)
        }
        out.sort { $0.time < $1.time }
        // Two that landed on one time (a freeze frame): the later one wins.
        var unique: [Keyframe] = []
        for k in out {
            if let last = unique.last, last.time == k.time { unique[unique.count - 1] = k } else { unique.append(k) }
        }
        return unique
    }
}
