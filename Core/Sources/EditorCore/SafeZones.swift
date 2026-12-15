import Foundation

// Safe zones for the preview to draw, and a check that titles and captions stay clear of them:
// - each tall site's covered areas (TikTok, Shorts and Reels put buttons, the name, the caption and the sound over
//   the bottom and right of the video), from the sites' creator guides and common templates (approximate: the apps
//   move things now and then, and differ a little between phones);
// - title-safe (90%) and action-safe (93%) areas, as in broadcast (SMPTE ST 2046-1 / EBU R 95).
// Everything is in normalised frame coordinates: 0…1 across and down from the top-left corner.
// Docs: docs/effects-and-keyframes.md, "Export".

/// A rectangle in fractions of the frame, from its top-left corner, y down.
public struct NormalizedRect: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    /// The frame shrunk by `fraction` of its width and height on each side.
    public static func inset(_ fraction: Double) -> NormalizedRect {
        NormalizedRect(x: fraction, y: fraction, width: 1 - 2 * fraction, height: 1 - 2 * fraction)
    }

    public func intersection(_ other: NormalizedRect) -> NormalizedRect? {
        let x0 = max(x, other.x), y0 = max(y, other.y)
        let x1 = min(maxX, other.maxX), y1 = min(maxY, other.maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return NormalizedRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Whether `other` lies wholly inside (with a hair of tolerance for rounding).
    public func contains(_ other: NormalizedRect) -> Bool {
        let e = 1e-9
        return other.x >= x - e && other.y >= y - e && other.maxX <= maxX + e && other.maxY <= maxY + e
    }

    /// The part of this rectangle's area that `other` covers, 0…1.
    public func coveredFraction(by other: NormalizedRect) -> Double {
        guard area > 0, let shared = intersection(other) else { return 0 }
        return shared.area / area
    }

    /// The smallest rectangle around both.
    public func union(_ other: NormalizedRect) -> NormalizedRect {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let x0 = min(x, other.x), y0 = min(y, other.y)
        return NormalizedRect(x: x0, y: y0, width: max(maxX, other.maxX) - x0, height: max(maxY, other.maxY) - y0)
    }
}

/// One area a site's interface covers.
public struct CoveredArea: Hashable, Sendable, Identifiable {
    public var id: String
    /// What is there, in words ("Like, comment and share buttons").
    public var title: String
    public var rect: NormalizedRect

    public init(id: String, title: String, rect: NormalizedRect) {
        self.id = id; self.title = title; self.rect = rect
    }
}

/// What the preview draws over the picture for a site, and what titles are checked against.
public struct SafeZones: Hashable, Sendable {
    /// nil: only the title-safe and action-safe areas (a site that shows the video without anything over it).
    public var platform: SocialPlatform?
    /// The site's interface over the video (empty for sites that don't put anything over it).
    public var covered: [CoveredArea]
    /// Keep titles and text inside this.
    public var titleSafe: NormalizedRect
    /// Keep anything that matters inside this.
    public var actionSafe: NormalizedRect

    public init(platform: SocialPlatform?, covered: [CoveredArea], titleSafe: NormalizedRect = SafeZones.titleSafeArea,
                actionSafe: NormalizedRect = SafeZones.actionSafeArea) {
        self.platform = platform; self.covered = covered; self.titleSafe = titleSafe; self.actionSafe = actionSafe
    }

    /// 90% of the frame (5% in from each side).
    public static let titleSafeArea = NormalizedRect.inset(0.05)
    /// 93% of the frame (3.5% in from each side).
    public static let actionSafeArea = NormalizedRect.inset(0.035)

    /// The broadcast areas alone.
    public static let standard = SafeZones(platform: nil, covered: [])

    /// A site's zones. Sites that show the video without their interface over it get the broadcast areas only.
    /// The covered areas are for a tall 9:16 frame; for any other shape the site shows the video differently, and
    /// only the broadcast areas apply.
    public static func zones(for platform: SocialPlatform, width: Int = 1080, height: Int = 1920) -> SafeZones {
        guard platform.isVertical, height > width else { return SafeZones(platform: platform, covered: []) }
        return SafeZones(platform: platform, covered: covered(platform))
    }

    static func covered(_ platform: SocialPlatform) -> [CoveredArea] {
        func area(_ id: String, _ title: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CoveredArea {
            CoveredArea(id: id, title: title, rect: NormalizedRect(x: x, y: y, width: w, height: h))
        }
        switch platform {
        case .tikTok:
            return [area("top", "Following / For You tabs", 0, 0, 1, 0.08),
                    area("buttons", "Profile, like, comment, share buttons", 0.86, 0.33, 0.14, 0.47),
                    area("bottom", "Name, caption and sound", 0, 0.78, 1, 0.22)]
        case .youTubeShorts:
            return [area("top", "Search and menu", 0, 0, 1, 0.07),
                    area("buttons", "Like, dislike, comment, share, remix buttons", 0.84, 0.40, 0.16, 0.45),
                    area("bottom", "Title, channel, subscribe and sound", 0, 0.74, 1, 0.26)]
        case .instagramReels:
            // Meta's guide: keep 14% at the top and 35% at the bottom free of text.
            return [area("top", "Reels header and camera", 0, 0, 1, 0.14),
                    area("buttons", "Like, comment, share buttons", 0.86, 0.45, 0.14, 0.20),
                    area("bottom", "Name, caption and audio", 0, 0.65, 1, 0.35)]
        case .youTube, .twitch, .discord, .x:
            return []
        }
    }

    /// The frame minus the covered areas' bands: the largest rectangle that avoids every top and bottom band and
    /// the side buttons. A guide for where to put text; nil when nothing is covered.
    public var clearArea: NormalizedRect? {
        guard !covered.isEmpty else { return nil }
        var top = 0.0, bottom = 1.0, left = 0.0, right = 1.0
        for area in covered.map(\.rect) {
            if area.width >= 0.99 {
                if area.y <= 0.001 { top = max(top, area.maxY) } else if area.maxY >= 0.999 { bottom = min(bottom, area.y) }
            } else if area.x <= 0.001 {
                left = max(left, area.maxX)
            } else if area.maxX >= 0.999 {
                right = min(right, area.x)
            }
        }
        guard right > left, bottom > top else { return nil }
        return NormalizedRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    // MARK: The check

    /// Checks pieces of text (titles, captions) against these zones. A piece warns when more than `tolerance` of it
    /// is under a covered area, or when it pokes out of the title-safe area.
    public func check(_ items: [SafeZoneItem], tolerance: Double = 0.02) -> [SafeZoneWarning] {
        var found: [SafeZoneWarning] = []
        for item in items where !item.rect.isEmpty {
            var covering: [CoveredArea] = []
            for area in covered where item.rect.coveredFraction(by: area.rect) > tolerance {
                covering.append(area)
            }
            if !covering.isEmpty {
                found.append(SafeZoneWarning(item: item, kind: .covered(platform: platform, areas: covering)))
            } else if !titleSafe.contains(item.rect) {
                found.append(SafeZoneWarning(item: item, kind: .outsideTitleSafe))
            }
        }
        return found
    }
}

/// A piece of text on screen to check: a title or caption clip, where it is drawn.
public struct SafeZoneItem: Hashable, Sendable {
    public var clipID: UUID
    /// The title's words (shortened), to name it in the warning.
    public var name: String
    public var rect: NormalizedRect
    public var isCaption: Bool

    public init(clipID: UUID, name: String, rect: NormalizedRect, isCaption: Bool = false) {
        self.clipID = clipID; self.name = name; self.rect = rect; self.isCaption = isCaption
    }
}

public struct SafeZoneWarning: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case covered(platform: SocialPlatform?, areas: [CoveredArea])
        case outsideTitleSafe
    }

    public var item: SafeZoneItem
    public var kind: Kind

    public init(item: SafeZoneItem, kind: Kind) { self.item = item; self.kind = kind }

    public var message: String {
        let what = item.isCaption ? "Captions" : "The title “\(item.name)”"
        switch kind {
        case .covered(let platform, let areas):
            let names = areas.map { $0.title.lowercased() }.joined(separator: " and ")
            let site = platform.map { "\($0.title)'s " } ?? "the app's "
            return "\(what) sit under \(site)\(names). Move them up or toward the middle."
        case .outsideTitleSafe:
            return "\(what) reach close to the edge of the frame (outside the title-safe area) and may be cut off."
        }
    }
}

// MARK: Where titles are drawn

extension Project {
    /// Where each title and caption is drawn in a frame of `width` × `height` (by default the project's), worked
    /// out from its words, size and transform the way the title renderer lays them out: centred, wrapped inside 88%
    /// of the width. The letters' widths are estimated (about 0.55 of their height on average for the usual bold
    /// sans-serif fonts), so treat it as a close guide; the engine can pass exact rectangles to `SafeZones.check`.
    /// Only clips in `range` (default: the whole timeline) on video tracks that are drawn; keyframed position and
    /// scale use their resting values.
    public func textItems(in range: TimeRange? = nil, width: Int? = nil, height: Int? = nil,
                          includeCaptions: Bool = true) -> [SafeZoneItem] {
        let w = Double(max(1, width ?? settings.width)), h = Double(max(1, height ?? settings.height))
        var items: [SafeZoneItem] = []
        for track in tracks where track.kind == .video && !track.hidden {
            if track.isCaptions && !includeCaptions { continue }
            for clip in track.clips {
                guard let title = clip.title, !title.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if let range, clip.range.end <= range.start || clip.range.start >= range.end { continue }
                guard let rect = Project.textRect(title, transform: clip.transform, width: w, height: h) else { continue }
                let words = title.text.replacingOccurrences(of: "\n", with: " ")
                let name = words.count > 24 ? String(words.prefix(23)) + "…" : words
                items.append(SafeZoneItem(clipID: clip.id, name: name, rect: rect, isCaption: track.isCaptions))
            }
        }
        return items
    }

    /// Titles and captions that sit under a site's interface or near the frame's edge, for an export in `settings`
    /// (its range, output shape and whether captions are drawn).
    public func safeZoneWarnings(for platform: SocialPlatform?, settings: ExportSettings = ExportSettings()) -> [SafeZoneWarning] {
        let size = settings.resolution.size(projectWidth: self.settings.width, projectHeight: self.settings.height)
        let zones = platform.map { SafeZones.zones(for: $0, width: size.width, height: size.height) } ?? .standard
        let range = settings.range.resolve(in: self)
        let items = textItems(in: range, width: size.width, height: size.height, includeCaptions: settings.includeCaptions)
        return zones.check(items)
    }

    /// The estimated box of a title's letters in a frame (fractions of it).
    static func textRect(_ title: TitleContent, transform t: ClipTransform, width w: Double, height h: Double) -> NormalizedRect? {
        let fontSize = max(4, h * title.size)
        let lineHeight = fontSize * 1.2
        let charWidth = fontSize * 0.55
        let available = max(1, w * 0.88)
        var lines = 0
        var widest = 0.0
        for paragraph in title.displayText.components(separatedBy: "\n") {
            // Greedy wrapping by words, as TextKit does.
            var line = 0.0
            var count = 1
            for word in paragraph.split(separator: " ", omittingEmptySubsequences: true) {
                let wordWidth = Double(word.count) * charWidth
                let withWord = line == 0 ? wordWidth : line + charWidth + wordWidth
                if withWord > available, line > 0 {
                    widest = max(widest, line)
                    count += 1
                    line = min(wordWidth, available)
                } else {
                    line = min(withWord, available)
                }
            }
            widest = max(widest, line)
            lines += count
        }
        guard lines > 0, widest > 0 else { return nil }
        let boxW = widest, boxH = Double(lines) * lineHeight
        // The text block is centred in a frame-sized picture (left or right aligned blocks still span the same
        // lines; their box is placed by alignment inside the 88% column).
        var cx = w / 2
        switch title.alignment {
        case .leading: cx = w * 0.06 + boxW / 2
        case .trailing: cx = w * 0.94 - boxW / 2
        case .center: break
        }
        let cy = h / 2
        // The picture is scaled about its centre, turned, then moved by (x, y) frame widths / heights.
        let s = t.scale.isFinite ? t.scale : 1
        let angle = (t.rotation.isFinite ? t.rotation : 0) * .pi / 180
        let corners = [(-boxW / 2, -boxH / 2), (boxW / 2, -boxH / 2), (boxW / 2, boxH / 2), (-boxW / 2, boxH / 2)]
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for (dx, dy) in corners {
            // Relative to the frame's centre, scaled, turned clockwise (y down).
            let px = (cx - w / 2 + dx) * s, py = (cy - h / 2 + dy) * s
            let rx = px * cos(angle) - py * sin(angle), ry = px * sin(angle) + py * cos(angle)
            let fx = w * (0.5 + t.x) + rx, fy = h * (0.5 + t.y) + ry
            minX = min(minX, fx); minY = min(minY, fy); maxX = max(maxX, fx); maxY = max(maxY, fy)
        }
        guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return nil }
        return NormalizedRect(x: minX / w, y: minY / h, width: (maxX - minX) / w, height: (maxY - minY) / h)
    }
}
