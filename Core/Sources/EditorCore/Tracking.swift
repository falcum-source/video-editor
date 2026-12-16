import Foundation

// Point and object tracking: the app follows a box through a clip's frames (Vision) and hands the boxes here as a
// `TrackedPath` in the clip's media time. Here they become keyframes:
// - a mask that follows the box (`followTrack(_:withMask:in:)`), e.g. to blur a gamertag (a `.blur` mask);
// - another clip that follows it on the timeline (`attach(_:to:of:anchor:)`), e.g. a title over a player;
// - one blur mask per face (`FaceTracks.link`, then `addRedactionMasks`).
// Boxes are in the clip's OWN picture, like masks: centre from the picture's centre in picture widths and heights
// (y down), size in picture widths and heights.

// MARK: - Boxes and paths

public struct PictureBox: Hashable, Codable, Sendable {
    public var centerX: Double
    public var centerY: Double
    public var width: Double
    public var height: Double

    public init(centerX: Double, centerY: Double, width: Double, height: Double) {
        self.centerX = centerX; self.centerY = centerY; self.width = width; self.height = height
    }

    /// From a rectangle given as Vision gives them: 0…1 of the picture, from its lower-left corner, y up.
    public init(lowerLeftX x: Double, y: Double, width: Double, height: Double) {
        self.init(centerX: x + width / 2 - 0.5, centerY: 0.5 - (y + height / 2), width: width, height: height)
    }

    /// As Vision takes rectangles: 0…1 of the picture from its lower-left corner, y up.
    public var lowerLeft: (x: Double, y: Double, width: Double, height: Double) {
        (centerX + 0.5 - width / 2, 0.5 - centerY - height / 2, width, height)
    }

    /// The box made `factor` times as wide and high about its centre.
    public func grown(by factor: Double) -> PictureBox {
        PictureBox(centerX: centerX, centerY: centerY, width: width * factor, height: height * factor)
    }

    /// How much two boxes overlap: their shared area over their joint area, 0…1.
    public func overlap(_ other: PictureBox) -> Double {
        let a = lowerLeft, b = other.lowerLeft
        let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
        let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
        guard w > 0, h > 0 else { return 0 }
        let shared = w * h
        let joint = a.width * a.height + b.width * b.height - shared
        return joint > 0 ? shared / joint : 0
    }

    /// The box after a change of the picture (`CameraPose`, in picture heights) of a picture `aspect` wide and 1
    /// high: its centre moved, its size scaled (a turn doesn't turn it: boxes stay upright).
    public func mapped(by pose: CameraPose, aspect: Double) -> PictureBox {
        let p = pose.apply(centerX * aspect, centerY)
        return PictureBox(centerX: p.x / aspect, centerY: p.y, width: width * pose.scale, height: height * pose.scale)
    }

    func interpolated(to other: PictureBox, _ f: Double) -> PictureBox {
        PictureBox(centerX: centerX + (other.centerX - centerX) * f, centerY: centerY + (other.centerY - centerY) * f,
                   width: width + (other.width - width) * f, height: height + (other.height - height) * f)
    }

    var isFinite: Bool { centerX.isFinite && centerY.isFinite && width.isFinite && height.isFinite }
}

/// Where the followed thing was at one frame.
public struct TrackSample: Hashable, Sendable {
    /// The clip's media time.
    public var time: Time
    public var box: PictureBox
    /// How sure the tracker was, 0…1.
    public var confidence: Double

    public init(time: Time, box: PictureBox, confidence: Double = 1) {
        self.time = time; self.box = box; self.confidence = confidence
    }
}

/// A followed box over time, in a clip's media time: sorted, one sample per time.
public struct TrackedPath: Hashable, Sendable {
    public private(set) var samples: [TrackSample]

    /// Sorted by time; of samples at the same time the last given is kept; boxes that aren't numbers are dropped.
    public init(_ samples: [TrackSample]) {
        var byTime: [Time: TrackSample] = [:]
        for s in samples where s.box.isFinite { byTime[s.time] = s }
        self.samples = byTime.values.sorted { $0.time < $1.time }
    }

    public var isEmpty: Bool { samples.isEmpty }
    public var span: ClosedRange<Time>? { samples.first.map { $0.time...samples[samples.count - 1].time } }

    /// The box at a media time: between samples by straight lines, the first or last one's outside.
    public func box(at time: Time) -> PictureBox? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if time <= first.time { return first.box }
        if time >= last.time { return last.box }
        var low = 0, high = samples.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if samples[mid].time <= time { low = mid } else { high = mid - 1 }
        }
        let a = samples[low], b = samples[low + 1]
        return a.box.interpolated(to: b.box, Double((time - a.time).flicks) / Double(max(1, (b.time - a.time).flicks)))
    }

    /// This path and another one (a backward run and a forward one) as one; where both have a time, `other` wins.
    public func merged(with other: TrackedPath) -> TrackedPath { TrackedPath(samples + other.samples) }

    /// Every box changed (e.g. into the stabilised picture).
    public func mapped(_ change: (TrackSample) -> PictureBox) -> TrackedPath {
        TrackedPath(samples.map { TrackSample(time: $0.time, box: change($0), confidence: $0.confidence) })
    }

    /// Only the samples within a stretch of media time.
    public func clipped(to range: ClosedRange<Time>) -> TrackedPath {
        TrackedPath(samples.filter { range.contains($0.time) })
    }

    /// Jitter taken out: every number smoothed with a Gaussian `seconds` wide (one standard deviation).
    public func smoothed(seconds: Double) -> TrackedPath {
        guard samples.count > 2, seconds > 0 else { return self }
        let sigma = seconds / Stabilizer.frameSeconds(samples.map(\.time))
        let x = Stabilizer.smooth(samples.map(\.box.centerX), sigma: sigma)
        let y = Stabilizer.smooth(samples.map(\.box.centerY), sigma: sigma)
        let w = Stabilizer.smooth(samples.map(\.box.width), sigma: sigma)
        let h = Stabilizer.smooth(samples.map(\.box.height), sigma: sigma)
        return TrackedPath(samples.indices.map {
            TrackSample(time: samples[$0].time, box: PictureBox(centerX: x[$0], centerY: y[$0], width: max(0, w[$0]),
                                                                 height: max(0, h[$0])),
                        confidence: samples[$0].confidence)
        })
    }

    /// The usual gap between samples (1/30 s when unknown).
    public var sampleGap: Time { Time(seconds: Stabilizer.frameSeconds(samples.map(\.time))) }
}

// Written in files as {"time", "box", "confidence"} and {"samples": [...]} (a caption speaker's `followPath`).
extension TrackSample: Codable {
    private enum CodingKeys: String, CodingKey { case time, box, confidence }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(time: try c.decode(Time.self, forKey: .time), box: try c.decode(PictureBox.self, forKey: .box),
                  confidence: try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(time, forKey: .time); try c.encode(box, forKey: .box); try c.encode(confidence, forKey: .confidence)
    }
}

extension TrackedPath: Codable {
    private enum CodingKeys: String, CodingKey { case samples }
    /// Read as made (sorted, one per time, boxes that aren't numbers dropped).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try c.decodeIfPresent([TrackSample].self, forKey: .samples) ?? [])
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(samples, forKey: .samples)
    }
}

// MARK: - Fewer keyframes

public enum KeyframeReducer {
    /// The fewest keyframes (straight lines between them) that stay within `tolerance` of every value: the
    /// Ramer–Douglas–Peucker way. Points must be in time order; the first and last are always kept.
    public static func reduce(_ points: [(time: Time, value: Double)], tolerance: Double,
                              easing: Easing = .linear) -> [Keyframe] {
        guard points.count > 2 else { return points.map { Keyframe(time: $0.time, value: $0.value, easing: easing) } }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true; keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (a, b) = stack.popLast() {
            guard b > a + 1 else { continue }
            let ta = Double(points[a].time.flicks), tb = Double(points[b].time.flicks)
            var worst = -1.0, at = -1
            for i in (a + 1)..<b {
                let f = tb > ta ? (Double(points[i].time.flicks) - ta) / (tb - ta) : 0
                let line = points[a].value + (points[b].value - points[a].value) * f
                let off = abs(points[i].value - line)
                if off > worst { worst = off; at = i }
            }
            if worst > tolerance, at > 0 {
                keep[at] = true
                stack.append((a, at)); stack.append((at, b))
            }
        }
        return points.indices.filter { keep[$0] }.map { Keyframe(time: points[$0].time, value: points[$0].value, easing: easing) }
    }

    /// `keyframes` with those inside `span` replaced by `new` (those outside it are kept), in order.
    static func splice(_ keyframes: [Keyframe], _ new: [Keyframe], over span: ClosedRange<Time>) -> [Keyframe] {
        (keyframes.filter { !span.contains($0.time) } + new).sorted { $0.time < $1.time }
    }
}

// MARK: - Redaction masks

/// What a mask does. `.cut` is an ordinary mask (it decides what of the picture shows). `.blur` and `.pixelate`
/// cut nothing: they blur or pixelate the picture inside the mask (outside it, for an inverted one), by `amount`
/// pixels at a 1080-high frame. Made by "Blur faces" and for hiding a gamertag that a tracked mask follows.
public enum MaskMode: String, Codable, CaseIterable, Sendable {
    case cut, blur, pixelate

    public var title: String {
        switch self {
        case .cut: return "Mask"
        case .blur: return "Blur"
        case .pixelate: return "Pixelate"
        }
    }
}

extension Mask {
    public static let amountRange: ClosedRange<Double> = 1...200
    public static let defaultAmount = 40.0

    /// The masks that cut the picture (the others blur it).
    public static func cutting(_ masks: [Mask]) -> [Mask] { masks.filter { $0.mode == .cut } }
}

// MARK: - Faces

/// A frame's detected boxes (faces), for `FaceTracks.link`.
public struct DetectedFrame: Hashable, Sendable {
    public var time: Time
    public var boxes: [PictureBox]
    public init(time: Time, boxes: [PictureBox]) { self.time = time; self.boxes = boxes }
}

public enum FaceTracks {
    /// Joins boxes found frame by frame into one path per face: each box goes on with the path whose last box it
    /// overlaps most (or whose centre is close, for fast moves), best matches first. A path not seen for more than
    /// `maxGap` frames ends; paths seen in fewer than `minLength` frames are dropped (false finds).
    public static func link(_ frames: [DetectedFrame], minOverlap: Double = 0.15, maxGap: Int = 10,
                            minLength: Int = 3) -> [TrackedPath] {
        struct Open { var samples: [TrackSample]; var lastFrame: Int; var last: PictureBox }
        var open: [Open] = [], done: [[TrackSample]] = []
        for (f, frame) in frames.sorted(by: { $0.time < $1.time }).enumerated() {
            // Ended paths go first, so they can't take a new face.
            for path in open where f - path.lastFrame > maxGap { done.append(path.samples) }
            open.removeAll { f - $0.lastFrame > maxGap }
            var pairs: [(score: Double, path: Int, box: Int)] = []
            for (p, path) in open.enumerated() {
                for (b, box) in frame.boxes.enumerated() {
                    let overlap = path.last.overlap(box)
                    let reach = max(path.last.width, path.last.height, box.width, box.height)
                    let distance = hypot(path.last.centerX - box.centerX, path.last.centerY - box.centerY)
                    let close = reach > 0 && distance < 0.75 * reach ? 0.1 * (1 - distance / (0.75 * reach)) : 0
                    let score = overlap >= minOverlap ? overlap : close
                    if score > 0 { pairs.append((score, p, b)) }
                }
            }
            var usedPaths = Set<Int>(), usedBoxes = Set<Int>()
            for pair in pairs.sorted(by: { $0.score > $1.score })
            where !usedPaths.contains(pair.path) && !usedBoxes.contains(pair.box) {
                usedPaths.insert(pair.path); usedBoxes.insert(pair.box)
                let box = frame.boxes[pair.box]
                open[pair.path].samples.append(TrackSample(time: frame.time, box: box))
                open[pair.path].lastFrame = f
                open[pair.path].last = box
            }
            for (b, box) in frame.boxes.enumerated() where !usedBoxes.contains(b) {
                open.append(Open(samples: [TrackSample(time: frame.time, box: box)], lastFrame: f, last: box))
            }
        }
        done += open.map(\.samples)
        return done.filter { $0.count >= minLength }.map { TrackedPath($0) }.sorted { ($0.span?.lowerBound ?? .zero) < ($1.span?.lowerBound ?? .zero) }
    }
}

// MARK: - Edits

extension Project {
    /// How closely keyframes made from a track follow it, in picture or frame widths and heights.
    public static let trackTolerance = 0.0008

    /// Makes a mask follow a tracked path: keyframes on its position (and, with `followSize`, its width and height,
    /// grown by `padding`, e.g. 0.2 for a fifth larger) over the path's time; keyframes outside that time stay.
    /// Only the path's samples within the clip's media are used. One edit; `outOfRange` when none are.
    public mutating func followTrack(_ path: TrackedPath, withMask maskID: UUID, in clipID: UUID,
                                     followSize: Bool = true, padding: Double = 0) throws {
        let at = try locatedMask(maskID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        let used = path.clipped(to: clip.sourceRange.start...clip.sourceRange.end)
        guard let span = used.span else { throw EditError.outOfRange }
        var mask = clip.masks[at.mask]
        var parameters: [(MaskParameter, (PictureBox) -> Double)] = [(.centerX, \.centerX), (.centerY, \.centerY)]
        if followSize {
            parameters += [(.width, { $0.width * (1 + padding) }), (.height, { $0.height * (1 + padding) })]
        }
        for (parameter, value) in parameters {
            let points = used.samples.map { (time: $0.time, value: parameter.clamp(value($0.box))) }
            let keys = KeyframeReducer.reduce(points, tolerance: Project.trackTolerance)
            mask[parameter].keyframes = KeyframeReducer.splice(mask[parameter].keyframes, keys, over: span)
        }
        tracks[at.track].clips[at.clip].masks[at.mask] = mask
    }

    /// One mask per path that blurs (or pixelates) what the path follows, e.g. faces: an ellipse grown by
    /// `padding`, shown only while the path lasts (opacity held at 0 outside it). Gives the new masks.
    @discardableResult
    public mutating func addRedactionMasks(for paths: [TrackedPath], to clipID: UUID, mode: MaskMode = .blur,
                                           amount: Double = Mask.defaultAmount, shape: MaskShape = .ellipse,
                                           padding: Double = 0.3) throws -> [Mask] {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        let clip = tracks[at.track].clips[at.clip]
        let media = clip.sourceRange.start...clip.sourceRange.end
        var made: [Mask] = []
        for full in paths {
            let path = full.clipped(to: media)
            guard let span = path.span else { continue }
            var mask = Mask(shape: shape)
            mask.mode = mode == .cut ? .blur : mode
            mask.amount = min(max(amount.isFinite ? amount : Mask.defaultAmount, Mask.amountRange.lowerBound), Mask.amountRange.upperBound)
            mask[.feather] = Animatable(value: 12)
            made.append(mask)
            tracks[at.track].clips[at.clip].masks.append(mask)
            try followTrack(path, withMask: mask.id, in: clipID, followSize: true, padding: padding)
            // Shown from the path's first sample to one sample gap past its last.
            var opacity: [Keyframe] = []
            if span.lowerBound > media.lowerBound { opacity.append(Keyframe(time: media.lowerBound, value: 0, easing: .hold)) }
            opacity.append(Keyframe(time: span.lowerBound, value: 1, easing: .hold))
            let off = span.upperBound + path.sampleGap
            if off < media.upperBound { opacity.append(Keyframe(time: off, value: 0, easing: .hold)) }
            if let i = tracks[at.track].clips[at.clip].masks.firstIndex(where: { $0.id == mask.id }) {
                tracks[at.track].clips[at.clip].masks[i].opacity.keyframes = opacity.count > 1 ? opacity : []
            }
        }
        if let i = tracks[at.track].clips.firstIndex(where: { $0.id == clipID }) {
            let ids = Set(made.map(\.id))
            made = tracks[at.track].clips[i].masks.filter { ids.contains($0.id) }
        }
        return made
    }

    // MARK: Following on the timeline

    /// The picture's size in pixels as the clip shows it (upright); a title's is the frame's.
    public func pictureSize(of clip: Clip) -> (width: Double, height: Double) {
        let frame = (Double(settings.width), Double(settings.height))
        guard let item = mediaItem(clip.mediaID), item.kind != .title, item.width > 0, item.height > 0 else { return frame }
        return (Double(item.width), Double(item.height))
    }

    /// How much the clip's picture is scaled across and up by its fit mode (its own scale aside), as the
    /// compositor does it.
    public func fitScale(of clip: Clip) -> (x: Double, y: Double) {
        let picture = pictureSize(of: clip)
        let across = Double(settings.width) / picture.width, up = Double(settings.height) / picture.height
        switch clip.transform.fit {
        case .fit: return (min(across, up), min(across, up))
        case .fill: return (max(across, up), max(across, up))
        case .stretch: return (across, up)
        case .original:
            // One file pixel is one frame pixel (a title, sized to the frame, is not scaled).
            return (1, 1)
        }
    }

    /// Where a point of a clip's own picture (from its centre in picture widths and heights, y down) is in the
    /// frame at a timeline time, in frame widths and heights from the frame's centre (as `ClipTransform.x/y`), with
    /// the clip's animated position, scale and turn.
    public func framePoint(of clip: Clip, pictureX px: Double, pictureY py: Double, at time: Time) -> (x: Double, y: Double) {
        let t = clip.transform(at: time)
        let picture = pictureSize(of: clip), base = fitScale(of: clip)
        let x = px * picture.width * base.x * t.scale, y = py * picture.height * base.y * t.scale
        let a = t.rotation * .pi / 180
        let rx = x * cos(a) - y * sin(a), ry = x * sin(a) + y * cos(a)
        return (rx / Double(settings.width) + t.x, ry / Double(settings.height) + t.y)
    }

    /// Makes a clip (a title, a picture, another video, on a track above) follow a path tracked in another clip:
    /// position keyframes on the follower, in its own media time, wherever the two clips overlap on the timeline.
    /// The follower keeps the offset it has from the tracked thing at `anchor` (a timeline time; e.g. the playhead),
    /// so place it first, then attach. One edit; `outOfRange` when the path has nothing where the follower plays.
    public mutating func attach(_ followerID: UUID, to path: TrackedPath, of targetID: UUID, anchor: Time) throws {
        guard followerID != targetID else { throw EditError.outOfRange }
        let f = try located(followerID)
        guard let target = clip(targetID) else { throw EditError.noSuchClip }
        guard !tracks[f.track].locked else { throw EditError.trackLocked }
        guard tracks[f.track].kind == .video else { throw EditError.wrongTrackKind }
        let follower = tracks[f.track].clips[f.clip]
        // Path samples as timeline times where both clips play.
        var points: [(time: Time, sourceTime: Time, box: PictureBox)] = []
        for s in path.samples {
            let t = target.timelineTime(atSource: s.time)
            guard t >= target.start, t <= target.end, t >= follower.start, t <= follower.end else { continue }
            points.append((t, follower.sourceTime(at: t), s.box))
        }
        guard !points.isEmpty else { throw EditError.outOfRange }
        // The target's samples arrive in media order. Anchor in timeline order even on reverse playback.
        if points[0].time > points[points.count - 1].time { points.reverse() }
        let anchorTime = settings.frameRate.snap(anchor).clamped(points[0].time, points[points.count - 1].time)
        guard let anchorBox = path.box(at: target.sourceTime(at: anchorTime)) else { throw EditError.outOfRange }
        let thing = framePoint(of: target, pictureX: anchorBox.centerX, pictureY: anchorBox.centerY, at: anchorTime)
        let placed = follower.transform(at: anchorTime)
        let offset = (x: placed.x - thing.x, y: placed.y - thing.y)
        var xs: [(time: Time, value: Double)] = [], ys: [(time: Time, value: Double)] = []
        for p in points {
            let at = framePoint(of: target, pictureX: p.box.centerX, pictureY: p.box.centerY, at: p.time)
            xs.append((p.sourceTime, clampValue(at.x + offset.x, ClipProperty.x.range)))
            ys.append((p.sourceTime, clampValue(at.y + offset.y, ClipProperty.y.range)))
        }
        // Keyframe reduction and splicing both require ascending follower media times.
        if xs[0].time > xs[xs.count - 1].time { xs.reverse(); ys.reverse() }
        let span = xs[0].time...xs[xs.count - 1].time
        var keyframes = follower.keyframes
        keyframes.x = KeyframeReducer.splice(keyframes.x, KeyframeReducer.reduce(xs, tolerance: Project.trackTolerance / 2), over: span)
        keyframes.y = KeyframeReducer.splice(keyframes.y, KeyframeReducer.reduce(ys, tolerance: Project.trackTolerance / 2), over: span)
        keyframes.motionPath = nil   // follows the tracked points as they are, not a curve through them
        tracks[f.track].clips[f.clip].keyframes = keyframes
    }

    /// A mask's box over a stretch of the clip's media time, sampled every `step` (for re-using a tracked mask's
    /// keyframes as a path, e.g. to attach a title to it without tracking again).
    public func maskPath(_ maskID: UUID, in clipID: UUID, step: Time) -> TrackedPath? {
        guard let clip = clip(clipID), let mask = clip.masks.first(where: { $0.id == maskID }), step > .zero else { return nil }
        var samples: [TrackSample] = []
        var t = clip.sourceRange.start
        while t <= clip.sourceRange.end {
            samples.append(TrackSample(time: t, box: PictureBox(centerX: mask.value(.centerX, at: t), centerY: mask.value(.centerY, at: t),
                                                                width: mask.value(.width, at: t), height: mask.value(.height, at: t))))
            t += step
        }
        return TrackedPath(samples)
    }
}

private func clampValue(_ value: Double, _ range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
}
