import Foundation

// Layout presets: picture in picture, split screens and facecams, made from clips on stacked video tracks by setting
// their position and scale and a crop (a plain rectangle mask in the clip's own picture, `isLayoutMask`).
//
// - Everything is worked out in the project's frame, so a vertical 9:16 project gets layouts that fit it (a split
//   screen there is usually `stacked`; `SplitLayout.twoUp(for:)` picks).
// - A cell is filled (`LayoutOptions.fill`, the picture cropped to the cell's shape) or holds the whole picture
//   (bars of what is under it where the shapes differ). Which part of the picture to keep: a `PictureBox` (`region`,
//   e.g. the face of a webcam), the middle when nil.
// - Applying a layout sets the clip's position, scale and turn (their keyframes go), replaces its layout mask
//   (and any plain crop mask: a rectangle or ellipse that cuts, isn't inverted, has no feather, turn or animation),
//   and with `slideIn` keyframes the picture in from the nearest edge of the frame.
// - Rounded corners and circles come from the mask (`roundness`, an ellipse). Borders and drop shadows need an
//   effect the compositor doesn't have yet.

/// A corner of the frame.
public enum LayoutCorner: String, Codable, CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight

    public var title: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }
}

/// The shape a picture is cut to in its cell.
public enum LayoutShape: String, Codable, CaseIterable, Sendable {
    case rectangle, rounded, circle

    public var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .rounded: return "Rounded"
        case .circle: return "Circle"
        }
    }
}

/// A place in the frame for one picture: shares of the frame's width and height from its top-left corner.
public struct LayoutCell: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var centerX: Double { x + width / 2 }
    public var centerY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

/// How the pictures of a layout are put in their cells.
public struct LayoutOptions: Hashable, Codable, Sendable {
    /// Space between cells, as a share of the frame's shorter side.
    public var gap: Double
    /// Space between the cells and the frame's edges (and a picture in picture's distance from its corner), as a
    /// share of the frame's shorter side.
    public var margin: Double
    /// Rounded corners: 0 square … 1 as round as the shorter side allows.
    public var roundness: Double
    /// Fill each cell (the picture cropped to its shape) rather than show the whole picture inside it.
    public var fill: Bool
    /// Slides each picture in from the nearest edge of the frame over this long at the clip's start; nil: no motion.
    public var slideIn: Time?

    public init(gap: Double = 0.01, margin: Double = 0, roundness: Double = 0, fill: Bool = true, slideIn: Time? = nil) {
        self.gap = gap; self.margin = margin; self.roundness = roundness; self.fill = fill; self.slideIn = slideIn
    }

    public static let splitScreen = LayoutOptions()
    public static let pictureInPicture = LayoutOptions(gap: 0, margin: 0.04, roundness: 0.12)

    public static let gapRange: ClosedRange<Double> = 0...0.2
    public static let marginRange: ClosedRange<Double> = 0...0.3

    var clamped: LayoutOptions {
        func c(_ v: Double, _ r: ClosedRange<Double>, _ d: Double) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : d }
        var o = self
        o.gap = c(gap, LayoutOptions.gapRange, 0.01)
        o.margin = c(margin, LayoutOptions.marginRange, 0)
        o.roundness = c(roundness, 0...1, 0)
        if let s = slideIn, s <= .zero { o.slideIn = nil }
        return o
    }
}

/// Split screens: two, three or four pictures side by side in the frame.
public enum SplitLayout: String, Codable, CaseIterable, Sendable {
    /// Two halves, left and right.
    case sideBySide
    /// Two halves, top and bottom (the usual one for vertical video).
    case stacked
    case threeColumns
    case threeRows
    /// One big picture and two small ones: big on the left in a wide frame, on top in a tall one.
    case oneAndTwo
    /// Four pictures, two by two.
    case grid

    public var title: String {
        switch self {
        case .sideBySide: return "Side by side"
        case .stacked: return "Stacked"
        case .threeColumns: return "Three columns"
        case .threeRows: return "Three rows"
        case .oneAndTwo: return "One big, two small"
        case .grid: return "Grid of four"
        }
    }

    /// An SF Symbol for menus.
    public var symbol: String {
        switch self {
        case .sideBySide: return "rectangle.split.2x1"
        case .stacked: return "rectangle.split.1x2"
        case .threeColumns: return "rectangle.split.3x1"
        case .threeRows: return "rectangle.grid.1x2"
        case .oneAndTwo: return "rectangle.leadinghalf.inset.filled"
        case .grid: return "rectangle.split.2x2"
        }
    }

    public var cellCount: Int {
        switch self {
        case .sideBySide, .stacked: return 2
        case .threeColumns, .threeRows, .oneAndTwo: return 3
        case .grid: return 4
        }
    }

    /// The two-picture layout that suits a frame: side by side when it is wide, stacked when it is tall.
    public static func twoUp(for settings: ProjectSettings) -> SplitLayout {
        settings.width >= settings.height ? .sideBySide : .stacked
    }

    /// The cells, in the order clips fill them (top track first): left to right, top to bottom; the big one first.
    public func cells(frameWidth: Int, frameHeight: Int, options: LayoutOptions = .splitScreen) -> [LayoutCell] {
        let o = options.clamped
        let w = Double(max(1, frameWidth)), h = Double(max(1, frameHeight))
        let short = min(w, h)
        let gap = o.gap * short, margin = o.margin * short
        // The space inside the margin, in pixels.
        let inner = (x: margin, y: margin, w: max(1, w - 2 * margin), h: max(1, h - 2 * margin))
        func cell(_ x: Double, _ y: Double, _ cw: Double, _ ch: Double) -> LayoutCell {
            LayoutCell(x: x / w, y: y / h, width: max(1, cw) / w, height: max(1, ch) / h)
        }
        /// A grid of the space (or part of it), left to right then top to bottom.
        func grid(_ cols: Int, _ rows: Int, x: Double, y: Double, width: Double, height: Double) -> [LayoutCell] {
            let cw = (width - gap * Double(cols - 1)) / Double(cols)
            let ch = (height - gap * Double(rows - 1)) / Double(rows)
            var out: [LayoutCell] = []
            for r in 0..<rows {
                for c in 0..<cols {
                    out.append(cell(x + Double(c) * (cw + gap), y + Double(r) * (ch + gap), cw, ch))
                }
            }
            return out
        }
        switch self {
        case .sideBySide: return grid(2, 1, x: inner.x, y: inner.y, width: inner.w, height: inner.h)
        case .stacked: return grid(1, 2, x: inner.x, y: inner.y, width: inner.w, height: inner.h)
        case .threeColumns: return grid(3, 1, x: inner.x, y: inner.y, width: inner.w, height: inner.h)
        case .threeRows: return grid(1, 3, x: inner.x, y: inner.y, width: inner.w, height: inner.h)
        case .grid: return grid(2, 2, x: inner.x, y: inner.y, width: inner.w, height: inner.h)
        case .oneAndTwo:
            if w >= h {
                let half = (inner.w - gap) / 2
                return [cell(inner.x, inner.y, half, inner.h)]
                    + grid(1, 2, x: inner.x + half + gap, y: inner.y, width: half, height: inner.h)
            }
            let half = (inner.h - gap) / 2
            return [cell(inner.x, inner.y, inner.w, half)]
                + grid(2, 1, x: inner.x, y: inner.y + half + gap, width: inner.w, height: half)
        }
    }
}

/// Where a clip's picture goes to show in a cell: its transform, and the mask that crops it (nil: none needed).
public struct LayoutPlacement: Hashable, Sendable {
    public var transform: ClipTransform
    public var mask: Mask?
    /// The part of the picture that shows (picture widths and heights from its centre, as masks).
    public var shown: PictureBox
}

extension Project {
    /// The id of a clip's layout mask: the same each time, so applying another layout replaces it.
    static func layoutMaskID(of clipID: UUID) -> UUID {
        UUID.derived(clipID, UUID(uuid: (0x6c, 0x61, 0x79, 0x6f, 0x75, 0x74, 0x4d, 0x61, 0x73, 0x6b, 0, 0, 0, 0, 0, 1)))
    }

    /// Whether a mask is a layout's crop (or a plain crop like it, which a layout replaces): see the top of
    /// Layouts.swift.
    public static func isLayoutMask(_ mask: Mask, of clipID: UUID) -> Bool {
        if mask.id == layoutMaskID(of: clipID) { return true }
        return mask.mode == .cut && !mask.inverted && mask.feather.value == 0 && !mask.isAnimated
            && mask.rotation.value == 0 && mask.opacity.value == 1
    }

    /// The visible clips under a time that a layout can arrange, top track first: on video tracks that aren't
    /// hidden, not titles or adjustment layers (they lie over the pictures).
    public func layoutCandidates(at time: Time) -> [UUID] {
        var out: [UUID] = []
        for track in tracks.reversed() where track.kind == .video && !track.hidden {
            guard let clip = track.clip(at: time), let item = mediaItem(clip.mediaID),
                  item.kind == .video || item.kind == .image || item.kind == .sequence else { continue }
            out.append(clip.id)
        }
        return out
    }

    /// Where a clip's picture goes to show in a cell (see LayoutOptions; `region`: the part of the picture to
    /// keep, the whole picture when nil). Nothing changes; for previews and the layout edits.
    public func layoutPlacement(of clip: Clip, in cell: LayoutCell, region: PictureBox? = nil, fill: Bool = true,
                                shape: LayoutShape = .rectangle, roundness: Double = 0) -> LayoutPlacement {
        let fw = Double(settings.width), fh = Double(settings.height)
        let picture = pictureSize(of: clip), base = fitScale(of: clip)
        let pw = max(1, picture.width * base.x), ph = max(1, picture.height * base.y)   // frame pixels at scale 1
        var r = region ?? PictureBox(centerX: 0, centerY: 0, width: 1, height: 1)
        func finite(_ v: Double, _ d: Double) -> Double { v.isFinite ? v : d }
        r.width = min(max(finite(r.width, 1), 0.01), 1)
        r.height = min(max(finite(r.height, 1), 0.01), 1)
        r.centerX = min(max(finite(r.centerX, 0), -0.5 + r.width / 2), 0.5 - r.width / 2)
        r.centerY = min(max(finite(r.centerY, 0), -0.5 + r.height / 2), 0.5 - r.height / 2)
        let cw = max(1, cell.width * fw), ch = max(1, cell.height * fh)
        let across = cw / (r.width * pw), up = ch / (r.height * ph)
        let range = ClipProperty.scale.range
        let s = min(max(fill ? max(across, up) : min(across, up), range.lowerBound), range.upperBound)
        // The part that shows: the cell's size in picture units when filling (inside the region), else the region.
        let vw = fill ? min(1, cw / (s * pw)) : r.width
        let vh = fill ? min(1, ch / (s * ph)) : r.height
        let cx = min(max(r.centerX, -0.5 + vw / 2), 0.5 - vw / 2)
        let cy = min(max(r.centerY, -0.5 + vh / 2), 0.5 - vh / 2)
        let transform = ClipTransform(x: cell.centerX - 0.5 - cx * pw * s / fw, y: cell.centerY - 0.5 - cy * ph * s / fh,
                                      scale: s, rotation: 0, fit: clip.transform.fit)
        let shown = PictureBox(centerX: cx, centerY: cy, width: vw, height: vh)
        let round = shape == .rounded ? max(roundness, 0.12) : shape == .rectangle ? roundness : 0
        let cropped = vw < 0.999 || vh < 0.999
        guard cropped || round > 0 || shape == .circle else { return LayoutPlacement(transform: transform, mask: nil, shown: shown) }
        var mask = Mask(id: Project.layoutMaskID(of: clip.id), shape: shape == .circle ? .ellipse : .rectangle)
        mask.centerX.value = cx; mask.centerY.value = cy
        mask.width.value = vw; mask.height.value = vh
        mask.feather.value = 0
        mask.roundness.value = min(max(round, 0), 1)
        return LayoutPlacement(transform: transform, mask: mask, shown: shown)
    }

    /// Puts a clip's picture in a cell: transform (position, scale and turn keyframes go), layout mask, and the
    /// slide in. Only for clips with a picture of their own (not adjustment layers).
    mutating func putInCell(_ clipID: UUID, in cell: LayoutCell, region: PictureBox?, shape: LayoutShape,
                        options: LayoutOptions) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        var clip = tracks[at.track].clips[at.clip]
        guard let item = mediaItem(clip.mediaID), item.kind != .adjustment, item.kind != .audio else {
            throw EditError.wrongTrackKind
        }
        let placed = layoutPlacement(of: clip, in: cell, region: region, fill: options.fill, shape: shape,
                                     roundness: options.roundness)
        clip.transform = placed.transform
        for p in [ClipProperty.x, .y, .scale, .rotation] { clip.keyframes[p] = [] }
        let index = clip.masks.firstIndex { Project.isLayoutMask($0, of: clipID) }
        clip.masks.removeAll { Project.isLayoutMask($0, of: clipID) }
        if var mask = placed.mask {
            // A mask id is used once in the project: a copy of the clip may hold the same derived one.
            if tracks.contains(where: { $0.clips.contains { $0.id != clipID && $0.masks.contains { $0.id == mask.id } } }) {
                mask.id = UUID()
            }
            clip.masks.insert(mask, at: min(index ?? clip.masks.count, clip.masks.count))
        }
        tracks[at.track].clips[at.clip] = clip
        if let slide = options.slideIn { try slideIn(clipID, from: cell, over: slide) }
    }

    /// Keyframes that slide a placed picture in from the frame's edge nearest its cell, easing out, over `length`
    /// (at most the clip's length less a frame). Nothing for a clip shorter than two frames.
    mutating func slideIn(_ clipID: UUID, from cell: LayoutCell, over length: Time) throws {
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        let d = settings.frameRate.snap(min(length, clip.duration - frame))
        guard d >= frame else { return }
        let edges: [(property: ClipProperty, distance: Double, offset: Double)] = [
            (.x, cell.centerX, -(cell.maxX + 0.02)), (.x, 1 - cell.centerX, 1 - cell.x + 0.02),
            (.y, cell.centerY, -(cell.maxY + 0.02)), (.y, 1 - cell.centerY, 1 - cell.y + 0.02),
        ]
        guard let edge = edges.min(by: { $0.distance < $1.distance }) else { return }
        let final = clip.staticValue(of: edge.property)
        try setKeyframe(edge.property, of: clipID, at: clip.start, value: final + edge.offset, easing: .easeOut)
        try setKeyframe(edge.property, of: clipID, at: clip.start + d, value: final, easing: .linear)
    }

    // MARK: Layouts

    /// Arranges clips in a split screen: the first clip in the first cell and so on (pass them top track first,
    /// e.g. `layoutCandidates(at:)`). Clips past the layout's cells are left as they are. One edit.
    public mutating func applySplitLayout(_ layout: SplitLayout, to clipIDs: [UUID], options: LayoutOptions = .splitScreen) throws {
        var ids: [UUID] = []
        for id in clipIDs where !ids.contains(id) { ids.append(id) }
        guard !ids.isEmpty else { throw EditError.noSuchClip }
        let o = options.clamped
        let cells = layout.cells(frameWidth: settings.width, frameHeight: settings.height, options: o)
        try transact { p in
            for (id, cell) in zip(ids, cells) {
                try p.putInCell(id, in: cell, region: nil, shape: o.roundness > 0 ? .rounded : .rectangle, options: o)
            }
        }
    }

    /// The cell of a picture in picture: `size` of the frame's width (0.05…1), in a corner, `margin` from its
    /// edges, with the shape of the picture's part shown (`region`, the whole picture when nil); square for a circle.
    public func pictureInPictureCell(for clip: Clip, corner: LayoutCorner, size: Double, region: PictureBox? = nil,
                                     shape: LayoutShape = .rectangle, margin: Double = LayoutOptions.pictureInPicture.margin) -> LayoutCell {
        let fw = Double(settings.width), fh = Double(settings.height)
        let picture = pictureSize(of: clip)
        let r = region ?? PictureBox(centerX: 0, centerY: 0, width: 1, height: 1)
        let rw = min(max(r.width.isFinite ? r.width : 1, 0.01), 1), rh = min(max(r.height.isFinite ? r.height : 1, 0.01), 1)
        let aspect = shape == .circle ? 1 : (rw * picture.width) / max(1, rh * picture.height)
        let m = min(max(margin.isFinite ? margin : 0, 0), 0.3) * min(fw, fh)
        var w = min(max(size.isFinite ? size : 0.33, 0.05), 1) * fw
        var h = w / aspect
        // Kept inside the frame.
        let roomW = max(1, fw - 2 * m), roomH = max(1, fh - 2 * m)
        if w > roomW { h *= roomW / w; w = roomW }
        if h > roomH { w *= roomH / h; h = roomH }
        let x = corner.isLeft ? m : fw - m - w
        let y = corner.isTop ? m : fh - m - h
        return LayoutCell(x: x / fw, y: y / fh, width: w / fw, height: h / fh)
    }

    /// Shrinks a clip into a corner over what is under it, whole (`options.fill` is ignored). One edit.
    public mutating func applyPictureInPicture(_ clipID: UUID, corner: LayoutCorner, size: Double = 0.33,
                                               options: LayoutOptions = .pictureInPicture) throws {
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        var o = options.clamped
        o.fill = true
        let cell = pictureInPictureCell(for: clip, corner: corner, size: size, margin: o.margin)
        try transact { try $0.putInCell(clipID, in: cell, region: nil, shape: o.roundness > 0 ? .rounded : .rectangle, options: o) }
    }

    /// A webcam clip as a facecam over a game: cropped to the face (`face`, the whole picture when nil), `size` of
    /// the frame's width, in a corner, cut to a shape. One edit.
    public mutating func applyFacecam(_ clipID: UUID, face: PictureBox? = nil, corner: LayoutCorner = .bottomLeft,
                                      size: Double = 0.28, shape: LayoutShape = .rounded,
                                      options: LayoutOptions = .pictureInPicture) throws {
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        var o = options.clamped
        o.fill = true
        let cell = pictureInPictureCell(for: clip, corner: corner, size: size, region: face, shape: shape, margin: o.margin)
        try transact { try $0.putInCell(clipID, in: cell, region: face, shape: shape, options: o) }
    }

    /// One recording with the facecam in it (a game capture), made into a vertical-video layout: a copy of the clip
    /// on a video track above shows the face (`face`) across the top `faceShare` of the frame, the clip itself the
    /// game (`game`, the middle when nil) below. The copy is silent and not linked, so the sound plays once. Gives
    /// the copy's id. One edit.
    @discardableResult
    public mutating func applyFacecamSplit(_ clipID: UUID, face: PictureBox, game: PictureBox? = nil,
                                           faceShare: Double = 0.4, options: LayoutOptions = .splitScreen) throws -> UUID {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        let original = tracks[at.track].clips[at.clip]
        guard let item = mediaItem(original.mediaID), item.kind == .video || item.kind == .image || item.kind == .sequence else {
            throw EditError.wrongTrackKind
        }
        let o = options.clamped
        let share = min(max(faceShare.isFinite ? faceShare : 0.4, 0.15), 0.85)
        let fh = Double(settings.height), short = Double(min(settings.width, settings.height))
        let gap = o.gap * short / fh, margin = o.margin * short
        let mx = margin / Double(settings.width), my = margin / fh
        let inner = 1 - 2 * my - gap
        let top = LayoutCell(x: mx, y: my, width: 1 - 2 * mx, height: inner * share)
        let bottom = LayoutCell(x: mx, y: top.maxY + gap, width: 1 - 2 * mx, height: inner * (1 - share))
        return try transact { p in
            let trackID = p.tracks[at.track].id
            // A video track above it with room, else a new one on top.
            let above = p.tracks.indices.filter { $0 > at.track && p.tracks[$0].kind == .video }
            var target = above.first { t in !p.tracks[t].locked && !p.tracks[t].clips.contains { $0.range.overlaps(original.range) } }
            if target == nil {
                let id = p.addTrack(.video)
                target = p.tracks.firstIndex { $0.id == id }
            }
            guard let t = target, p.tracks.firstIndex(where: { $0.id == trackID }) != t else { throw EditError.noSuchTrack }
            var copy = original
            copy.id = UUID()
            copy.renewEffectIDs()
            copy.linkID = nil
            copy.muted = true
            copy.transitionIn = nil
            copy.audioEffects = []
            p.tracks[t].clips.append(copy)
            p.tracks[t].clips.sort { $0.start < $1.start }
            try p.putInCell(copy.id, in: top, region: face, shape: o.roundness > 0 ? .rounded : .rectangle, options: o)
            try p.putInCell(clipID, in: bottom, region: game, shape: o.roundness > 0 ? .rounded : .rectangle, options: o)
            return copy.id
        }
    }

    /// Back to the whole frame: position and turn to none, scale 1 (their keyframes go) and the layout mask off.
    /// The fit mode stays. One edit.
    public mutating func resetLayout(_ clipID: UUID) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        var clip = tracks[at.track].clips[at.clip]
        clip.transform = ClipTransform(fit: clip.transform.fit)
        for p in [ClipProperty.x, .y, .scale, .rotation] { clip.keyframes[p] = [] }
        clip.masks.removeAll { Project.isLayoutMask($0, of: clipID) }
        tracks[at.track].clips[at.clip] = clip
    }
}
