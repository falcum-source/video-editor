import Foundation

// Ready-made graphics built from shapes and titles (Graphics.swift): a lower third, a subscribe button, a progress
// bar, a countdown, a kill-feed banner and a facecam frame. A template is only a few ordinary clips: each part goes
// on a video track of its own above the lowest one (new tracks are added where none is free), all at the same
// place and length and linked, so they move and trim together and each can still be edited on its own. With
// `nest`, they become one compound clip instead (Nesting.swift).

public enum GraphicTemplate: String, Codable, CaseIterable, Sendable {
    case lowerThird, subscribeButton, progressBar, countdown, killFeed, facecamFrame

    public var title: String {
        switch self {
        case .lowerThird: return "Lower third"
        case .subscribeButton: return "Subscribe button"
        case .progressBar: return "Progress bar"
        case .countdown: return "Countdown"
        case .killFeed: return "Kill feed"
        case .facecamFrame: return "Facecam frame"
        }
    }

    /// How long it lasts when no length is asked for. nil: to the end of the timeline (at least 5 seconds).
    public var defaultDuration: Time? {
        switch self {
        case .lowerThird: return Time(seconds: 5)
        case .subscribeButton: return Time(seconds: 4)
        case .progressBar, .facecamFrame: return nil
        case .countdown: return Time(seconds: 10)
        case .killFeed: return Time(seconds: 4)
        }
    }
}

/// The words and colour a template is made with.
public struct TemplateOptions: Hashable, Codable, Sendable {
    /// The main words (a name; the killer's name in a kill feed; the facecam's label).
    public var text: String
    /// The second line (a role; the other player in a kill feed).
    public var detail: String
    public var accent: RGBA
    public var fontName: String

    public init(text: String = "", detail: String = "", accent: RGBA = RGBA(0.95, 0.2, 0.25),
                fontName: String = "AvenirNext-Heavy") {
        self.text = text; self.detail = detail; self.accent = accent; self.fontName = fontName
    }

    /// The words each template shows when none are given.
    public static func defaults(for template: GraphicTemplate) -> TemplateOptions {
        switch template {
        case .lowerThird: return TemplateOptions(text: "Your Name", detail: "What you do")
        case .subscribeButton: return TemplateOptions(text: "SUBSCRIBE")
        case .progressBar: return TemplateOptions()
        case .countdown: return TemplateOptions()
        case .killFeed: return TemplateOptions(text: "Player1", detail: "Player2", accent: RGBA(1, 0.8, 0.1))
        case .facecamFrame: return TemplateOptions(text: "LIVE")
        }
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
}

extension GraphicTemplate {
    /// The clips of the template for a frame of this shape (width / height), lowest first. A clip's keyframes are
    /// on its own clock from 0, so they play from the clip's start.
    public func parts(_ options: TemplateOptions, aspect: Double = 16.0 / 9.0) -> [TemplatePart] {
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9.0
        let accent = options.accent.clamped()
        let dark = RGBA(0.06, 0.06, 0.08, 0.85)
        let shadow = GraphicShadow(color: RGBA(0, 0, 0, 0.45), radius: 0.012, offsetX: 0, offsetY: 0.006)
        func text(_ words: String, size: Double, color: RGBA = .white, animation: TitleAnimation = .none) -> TitleContent {
            TitleContent(text: words, fontName: options.fontName, size: size, color: color, animation: animation)
        }
        func at(_ x: Double, _ y: Double) -> ClipTransform { ClipTransform(x: x, y: y) }
        let slideIn = TitleAnimation(inStyle: .slideUp, outStyle: .fade, inDuration: Time(seconds: 0.35),
                                     outDuration: Time(seconds: 0.25))
        let pop = TitleAnimation(inStyle: .pop, outStyle: .fade, inDuration: Time(seconds: 0.3), outDuration: Time(seconds: 0.2))
        // A reveal from nothing to all over the first moments: the bar slides open.
        func opening(_ shape: inout GraphicShape, over seconds: Double) {
            shape.parameters[GraphicParameter.reveal.rawValue] = Animatable(value: 1, keyframes: [
                Keyframe(time: .zero, value: 0, easing: .easeOut), Keyframe(time: Time(seconds: seconds), value: 1),
            ])
        }

        switch self {
        case .lowerThird:
            var bar = GraphicShape(kind: .rectangle, x: -0.22, y: 0.33, width: 0.4, height: 0.13, fill: dark, shadow: shadow)
            opening(&bar, over: 0.4)
            var stripe = GraphicShape(kind: .rectangle, x: -0.42 - 0.004, y: 0.33, width: 0.008, height: 0.13, fill: accent)
            opening(&stripe, over: 0.1)
            return [
                TemplatePart(name: "Lower third", title: text("", size: 0.05), graphic: GraphicContent(shapes: [bar, stripe]),
                             transform: .identity),
                TemplatePart(name: options.text, title: text(options.text, size: 0.05, animation: slideIn),
                             graphic: nil, transform: at(-0.22, 0.31)),
                TemplatePart(name: options.detail, title: text(options.detail, size: 0.032, color: RGBA(0.85, 0.85, 0.9),
                                                               animation: slideIn),
                             graphic: nil, transform: at(-0.22, 0.36)),
            ].filter { $0.graphic != nil || !$0.title.text.isEmpty }

        case .subscribeButton:
            let button = GraphicShape(kind: .roundedRectangle, width: 0.2, height: 0.1, cornerRadius: 0.5,
                                      fill: RGBA(0.85, 0.05, 0.05), shadow: shadow)
            return [TemplatePart(name: "Subscribe", title: text(options.text, size: 0.045, animation: pop),
                                 graphic: GraphicContent(shapes: [button]), transform: at(0.32, 0.36))]

        case .progressBar:
            let back = GraphicShape(kind: .rectangle, y: 0.48, width: 1, height: 0.012, fill: RGBA(1, 1, 1, 0.25))
            let front = GraphicShape(kind: .rectangle, y: 0.48, width: 1, height: 0.012, fill: accent,
                                     revealFollowsClip: true)
            return [TemplatePart(name: "Progress bar", title: text("", size: 0.04), graphic: GraphicContent(shapes: [back, front]),
                                 transform: .identity)]

        case .countdown:
            // A circle: as many pixels high as wide.
            let w = 0.14
            let ring = GraphicShape(kind: .ellipse, width: w, height: w * aspect, fill: dark,
                                    stroke: accent, strokeWidth: 0.008, shadow: shadow)
            return [TemplatePart(name: "Countdown", title: text("", size: 0.09),
                                 graphic: GraphicContent(shapes: [ring], counter: GraphicCounter(mode: .countdown, format: .seconds)),
                                 transform: .identity)]

        case .killFeed:
            var box = GraphicShape(kind: .roundedRectangle, x: 0.3, y: -0.4, width: 0.32, height: 0.065, cornerRadius: 0.15,
                                   fill: RGBA(0, 0, 0, 0.6))
            opening(&box, over: 0.15)
            let edge = GraphicShape(kind: .rectangle, x: 0.3 - 0.16 + 0.003, y: -0.4, width: 0.006, height: 0.065, fill: accent)
            let arrow = GraphicShape(kind: .arrow, x: 0.3, y: -0.4, width: 0.03, fill: nil, stroke: .white, strokeWidth: 0.006,
                                     arrowHead: 0.4)
            let quick = TitleAnimation(inStyle: .fade, outStyle: .fade, inDuration: Time(seconds: 0.15),
                                       outDuration: Time(seconds: 0.3))
            return [
                TemplatePart(name: "Kill feed", title: text("", size: 0.035), graphic: GraphicContent(shapes: [box, edge, arrow]),
                             transform: .identity),
                TemplatePart(name: options.text, title: text(options.text, size: 0.03, color: accent, animation: quick),
                             graphic: nil, transform: at(0.22, -0.4)),
                TemplatePart(name: options.detail, title: text(options.detail, size: 0.03, animation: quick),
                             graphic: nil, transform: at(0.38, -0.4)),
            ].filter { $0.graphic != nil || !$0.title.text.isEmpty }

        case .facecamFrame:
            // A 4:3 camera picture in the lower left corner.
            let w = 0.3, h = w * aspect * 3 / 4
            let border = GraphicShape(kind: .roundedRectangle, x: -0.32, y: 0.5 - h / 2 - 0.04, width: w, height: h,
                                      cornerRadius: 0.06, fill: nil, stroke: accent, strokeWidth: 0.008,
                                      shadow: GraphicShadow(color: accent.withAlpha(0.6), radius: 0.02, offsetX: 0, offsetY: 0))
            var parts = [TemplatePart(name: "Facecam frame", title: text("", size: 0.03),
                                      graphic: GraphicContent(shapes: [border]), transform: .identity)]
            if !options.text.isEmpty {
                let tagY = 0.5 - h - 0.04
                // The tag is drawn in the middle of its clip's picture, and the clip moves it onto the frame's
                // edge, so the words (always drawn in the middle) sit on it.
                let tag = GraphicShape(kind: .roundedRectangle, width: 0.08, height: 0.045, cornerRadius: 0.3, fill: accent)
                parts.append(TemplatePart(name: options.text, title: text(options.text, size: 0.026),
                                          graphic: GraphicContent(shapes: [tag]), transform: at(-0.32, tagY)))
            }
            return parts
        }
    }
}

extension RGBA {
    func withAlpha(_ a: Double) -> RGBA { RGBA(red, green, blue, a) }
}

extension Project {
    /// Puts a template on the timeline at `start` (on frames), each part on a video track of its own above the
    /// lowest one, free there (new tracks are added on top where needed), linked together; with `nest`, nested
    /// into one compound clip. `duration` nil: the template's own (`defaultDuration`; to the end of the timeline
    /// for a progress bar or facecam frame). Gives the clips placed, lowest first (the compound clip alone with
    /// `nest`).
    @discardableResult
    public mutating func addTemplate(_ template: GraphicTemplate, options: TemplateOptions? = nil, at start: Time,
                                     duration: Time? = nil, nest: Bool = false) throws -> [UUID] {
        let rate = settings.frameRate
        let begin = max(.zero, rate.snap(start))
        var length = duration ?? template.defaultDuration ?? max(Project.stillDuration, self.duration - begin)
        length = max(rate.frame, rate.floor(length))
        let parts = template.parts(options ?? TemplateOptions.defaults(for: template),
                                   aspect: Double(settings.width) / Double(max(1, settings.height)))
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
