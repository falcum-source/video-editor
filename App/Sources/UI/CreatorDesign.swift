import EditorCore
import Foundation

enum CreatorPreset: String, CaseIterable {
    case youtube, twitch, tiktok, like, next, chapter, live

    var title: String {
        switch self {
        case .youtube: "YouTube subscribe"
        case .twitch: "Twitch follow"
        case .tiktok: "TikTok follow"
        case .like: "Like reminder"
        case .next: "Watch next"
        case .chapter: "Chapter intro"
        case .live: "Live alert"
        }
    }

    var labels: [String] {
        switch self {
        case .youtube: ["Channel", "Subscribers", "Button"]
        case .tiktok: ["Handle", "Followers", "Button"]
        case .twitch: ["Channel", "Followers", "Button"]
        case .like: ["Headline", "Message", "Button"]
        case .next: ["Video", "Description", "Button"]
        case .chapter: ["Chapter", "Subtitle", "Number"]
        case .live: ["Channel", "Schedule", "Badge"]
        }
    }
}

struct CreatorLayer {
    let title: TitleContent
    let transform: ClipTransform
    let graphic: GraphicContent?
}

struct CreatorDesign {
    let preset: CreatorPreset
    var name: String
    var detail: String
    var action: String
    var accent: RGBA
    var fontName = "AvenirNext-Heavy"

    init(preset: CreatorPreset) {
        self.preset = preset
        let fields: (String, String, String, RGBA)
        switch preset {
        case .youtube: fields = ("Destinova", "128K subscribers", "Subscribe", RGBA(1, 0.21, 0.35))
        case .twitch: fields = ("NightShift", "42K followers", "Follow", RGBA(0.57, 0.28, 1))
        case .tiktok: fields = ("@afterhours", "86K followers", "Follow", RGBA(0.18, 0.90, 0.84))
        case .like: fields = ("Enjoying this?", "Support the channel", "Like", RGBA(0.04, 0.65, 0.55))
        case .next: fields = ("Neon sprint", "Behind the edit", "Watch next", RGBA(0.20, 0.48, 0.96))
        case .chapter: fields = ("Colour grading", "Building the look", "Part 02", RGBA(0.94, 0.54, 0.16))
        case .live: fields = ("After Hours", "Fridays at 8 PM", "LIVE", RGBA(0.93, 0.25, 0.42))
        }
        (name, detail, action, accent) = fields
    }

    // One design space for the gallery and the three linked timeline layers.
    func layers(aspect: Double) -> [CreatorLayer] {
        let w = min(0.76 / 600, 0.23 / (102 * aspect))
        let h = w * aspect
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(accent.red) + 0.7152 * linear(accent.green) + 0.0722 * linear(accent.blue)
        let ink = luminance > 0.19
            ? RGBA(0.03, 0.05, 0.10) : .white
        let radius: Double = switch preset {
        case .youtube, .like: 0.5
        case .twitch, .chapter: 0.12
        default: 0.22
        }

        // The backplate shares the first title's transform. Offset its shapes back to the card centre.
        func shape(_ kind: ShapeKind, _ x: Double, _ y: Double, _ width: Double, _ height: Double,
                   _ color: RGBA, corner: Double = 0, rotation: Double = 0) -> GraphicShape {
            GraphicShape(kind: kind, x: (x - 246) * w, y: (y - 37) * h, width: width * w, height: height * h,
                         rotation: rotation, cornerRadius: corner, fill: color, sides: 4)
        }
        func reveal(_ shape: GraphicShape, over seconds: Double) -> GraphicShape {
            var part = shape
            part.parameters[GraphicParameter.reveal.rawValue] = EditorCore.Animatable(value: 1, keyframes: [
                Keyframe(time: .zero, value: 0, easing: .easeOut), Keyframe(time: Time(seconds: seconds), value: 1)
            ])
            return part
        }
        var card = shape(.roundedRectangle, 300, 51, 600, 102, RGBA(0.07, 0.09, 0.15, 0.98), corner: radius)
        card.shadow = GraphicShadow()
        var parts = [reveal(card, over: 0.42), shape(.ellipse, 54, 51, 68, 68, accent)]
        switch preset {
        case .youtube, .like:
            parts.append(shape(.star, 54, 51, 42, 42, ink))
            if preset == .like { parts.append(shape(.star, 84, 23, 18, 18, accent)) }
        case .twitch:
            for (i, height) in [16.0, 30, 42, 24, 14].enumerated() {
                parts.append(shape(.roundedRectangle, 36 + Double(i) * 9, 51, 5, height, ink, corner: 0.5))
            }
        case .tiktok:
            parts.append(shape(.roundedRectangle, 54, 51, 30, 48, ink, corner: 0.22, rotation: 12))
            parts.append(shape(.rectangle, 54, 51, 16, 4, accent))
            parts.append(shape(.rectangle, 54, 51, 4, 16, accent))
        case .next:
            for x in [46.0, 62] {
                parts.append(shape(.rectangle, x, 44, 20, 6, ink, rotation: 45))
                parts.append(shape(.rectangle, x, 58, 20, 6, ink, rotation: -45))
            }
        case .chapter:
            for y in [40.0, 51, 62] { parts.append(shape(.rectangle, 54, y, 34, 5, ink)) }
        case .live:
            parts.append(shape(.ellipse, 54, 51, 38, 38, ink))
            parts.append(shape(.ellipse, 54, 51, 24, 24, accent))
        }
        let badge = GraphicShape(kind: .roundedRectangle, width: 168 * w, height: 54 * h,
                                 cornerRadius: radius, fill: accent)
        func layer(_ words: String, at x: Double, _ y: Double, size: Double, maxWidth: Double,
                   color: RGBA, style: TextAnimationStyle, shapes: [GraphicShape] = []) -> CreatorLayer {
            let fitted = min(size, maxWidth / max(1, Double(words.count) * 0.72))
            let motion = TitleAnimation(inStyle: style, outStyle: .fade, inDuration: Time(seconds: 0.5))
            let title = TitleContent(text: words, fontName: fontName, size: max(0.01, fitted * h),
                                     color: color, animation: motion)
            return CreatorLayer(title: title, transform: ClipTransform(x: (x - 300) * w, y: (y - 51) * h),
                                graphic: shapes.isEmpty ? nil : GraphicContent(shapes: shapes))
        }
        return [
            layer(name, at: 246, 37, size: 29, maxWidth: 284, color: .white, style: .slideUp, shapes: parts),
            layer(detail, at: 246, 70, size: 19, maxWidth: 284, color: RGBA(0.77, 0.81, 0.90), style: .fade),
            layer(action, at: 494, 51, size: 21, maxWidth: 150, color: ink, style: .pop,
                  shapes: [reveal(badge, over: 0.32)])
        ]
    }

    func insert(into project: inout Project, at time: Time, seconds: Int, nest: Bool) throws -> UUID {
        let aspect = Double(project.settings.width) / Double(max(1, project.settings.height))
        let content = layers(aspect: aspect)
        // The existing lower third allocates three linked, non-overlapping title tracks in drawing order.
        let ids = try project.addTemplate(.lowerThird, at: time, duration: Time(seconds: Double(seconds)))
        guard ids.count == content.count, let first = ids.first else { throw EditError.outOfRange }
        for (id, part) in zip(ids, content) {
            try project.setTitle(id, part.title)
            try project.setGraphic(id, part.graphic)
            try project.adjust(id) {
                $0.transform = part.transform
                $0.fadeOut = Time(seconds: 0.4)
            }
        }
        return nest ? try project.nest(clipIDs: ids, name: preset.title) : first
    }
}
