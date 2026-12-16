import EditorCore
import Foundation

/// Game dialogue follows a visible subject. The picture never changes a
/// transcript speaker, and no face descriptors or images go into the project.
enum DialogueTracking {
    static let thumbnailSide = 512.0

    struct Probe: Sendable {
        let caption: Int
        let time: Time
        let target: Clip?

        /// The reverse renderer shows the frame preceding an exact cut.
        var source: Time? {
            guard let target else { return nil }
            let t = target.sourceTime(at: time)
            return target.reversed && !target.freeze ? t - Time(flicks: 1) : t
        }
    }

    struct Plan: Sendable {
        let track: Int
        var probes: [Probe] = []
        var limited = false
    }

    /// Use the displayed shot at each requested instant, never scan unrelated
    /// parts of the asset. Overlays with a second picture, nested sequences and
    /// transitions don't identify a unique person in the final composition.
    static func plan(_ project: Project, trackID: UUID, limit: Int = 360,
                     selected: Set<UUID>? = nil) throws -> Plan {
        try Task.checkCancellation()
        guard let track = project.tracks.firstIndex(where: { $0.id == trackID }),
              project.tracks[track].isCaptions else { throw EditError.wrongTrackKind }
        guard !project.tracks[track].locked else { throw EditError.trackLocked }
        var result = Plan(track: track)
        guard !project.tracks[track].hidden else { return result }
        let rate = project.settings.frameRate
        let captions = project.tracks[track].clips
        var segmentIndex = 0
        let segments = RenderPlan.videoSegments(project)
        for (index, cue) in captions.enumerated() {
            try Task.checkCancellation()
            if let selected, !selected.contains(cue.id) { continue }
            guard cue.isEnabled, let title = cue.title, !title.text.isEmpty, !cue.isRemapped,
                  cue.keyframes.x.isEmpty, cue.keyframes.y.isEmpty, cue.keyframes.motionPath == nil,
                  Set(title.words.map(\.speaker)).count <= 1 else { continue }
            while segmentIndex < segments.count, segments[segmentIndex].range.end <= cue.start { segmentIndex += 1 }
            var i = segmentIndex
            let first = result.probes.count
            while i < segments.count, segments[i].range.start < cue.end {
                let segment = segments[i]
                i += 1
                let start = rate.ceil(max(cue.start, segment.range.start))
                let end = min(cue.end, segment.range.end)
                guard start < end else { continue }
                let last = rate.ceil(end) - rate.frame
                let layers = segment.layers.filter { $0.clip.title == nil }
                let target: Clip?
                if layers.count == 1, let layer = layers.first, layer.transition == nil, layer.nested == nil,
                   !layer.isAdjustment, project.mediaItem(layer.clip.mediaID)?.kind == .video,
                   canMap(layer.clip) {
                    target = layer.clip
                } else {
                    target = nil
                }
                // Include the last displayed picture, not a frame of the next
                // shot. Very short captions still get two observations.
                let steps = max(1, Int(((last - start).seconds * 6).rounded()))
                let count = target == nil || start == last ? 1 : steps + 1
                guard result.probes.count + count <= limit else {
                    result.probes.removeSubrange(first...)
                    result.limited = true
                    return result
                }
                for step in 0..<count {
                    let time = rate.snap(start + (last - start).scaled(by: Double(step) / Double(steps)))
                    if result.probes.last?.time == time { continue }
                    let visible = (target?.opacity(at: time) ?? 0) > 0.05
                    result.probes.append(Probe(caption: index, time: time, target: visible ? target : nil))
                }
            }
        }
        return result
    }

    static func canMap(_ clip: Clip) -> Bool {
        guard !clip.masks.contains(where: { $0.mode == .cut }) else { return false }
        for effect in clip.effects where effect.enabled {
            switch effect.kind {
            case .mirror, .kaleidoscope, .cameraShake, .zoomPunch, .glitch, .lensDistortion,
                 .rgbSplit, .vhs, .radialBlur, .letterbox, .chromaKey, .unsupported:
                return false
            default: break
            }
        }
        return true
    }

    /// Require agreement when both detectors see a subject. An upper-body
    /// rectangle provides a head estimate for a character facing away.
    static func subject(faces: [PictureBox], people: [PictureBox]) -> PictureBox? {
        guard faces.count <= 1, people.count <= 1 else { return nil }
        if let face = faces.first {
            if let body = people.first {
                guard abs(face.centerX - body.centerX) <= body.width / 2,
                      abs(face.centerY - body.centerY) <= body.height / 2 else { return nil }
            }
            return face
        }
        guard let body = people.first else { return nil }
        return PictureBox(centerX: body.centerX, centerY: body.centerY - body.height * 0.32,
                          width: body.width * 0.45, height: body.height * 0.36)
    }

    struct Point {
        var x: Double
        var y: Double
    }

    /// Upright, stabilised Vision boxes are in picture space. Clip crop
    /// changes alpha before the animated scale, fit and rotation are applied.
    static func point(_ head: PictureBox, probe: Probe, project: Project) -> Point? {
        guard let target = probe.target else { return nil }
        // A few pixels of noise on a low-resolution recording can otherwise
        // become a large moving target once the editor enlarges the image.
        let size = project.pictureSize(of: target)
        let sampling = min(1, thumbnailSide / max(size.width, size.height))
        guard head.width * size.width * sampling >= 8, head.height * size.height * sampling >= 8 else { return nil }
        let l = head.centerX - head.width / 2, r = head.centerX + head.width / 2
        let t = head.centerY - head.height / 2, b = head.centerY + head.height / 2
        guard l >= -0.5, r <= 0.5, t >= -0.5, b <= 0.5 else { return nil }
        for crop in target.effects where crop.enabled && crop.kind == .crop {
            let time = target.sourceTime(at: probe.time)
            guard l >= crop.value("left", at: time) - 0.5, r <= 0.5 - crop.value("right", at: time),
                  t >= crop.value("top", at: time) - 0.5, b <= 0.5 - crop.value("bottom", at: time) else { return nil }
        }
        var top = 0.5
        for (x, y) in [(l, t), (r, t), (l, b), (r, b)] {
            let p = project.framePoint(of: target, pictureX: x, pictureY: y, at: probe.time)
            guard abs(p.x) <= 0.5, abs(p.y) <= 0.5 else { return nil }
            top = min(top, p.y)
        }
        let center = project.framePoint(of: target, pictureX: head.centerX, pictureY: head.centerY, at: probe.time)
        // Leave room for the outline and pop above the face. Never cover
        // someone's eyes when there isn't enough headroom.
        let y = top - 0.065
        guard y >= -0.42 else { return nil }
        return Point(x: center.x, y: min(y, 0.36))
    }
}

extension DialogueTracking {
    /// A continuous shot can use the normal tracking attachment. Vision
    /// reports centres in the source picture. The eased label and its safe
    /// area are in the output frame. Project the smoothed path back into the
    /// picture, retaining the measured box and the initial headroom.
    private static func attach(_ probes: ArraySlice<Probe>, heads: [PictureBox?], xs: [Keyframe], ys: [Keyframe],
                               track: Int, in project: inout Project) throws -> Bool {
        guard let first = probes.first, let target = first.target, !target.freeze,
              project.clip(target.id) == target, let head = heads[probes.startIndex],
              xs.allSatisfy({ $0.easing == .linear }) else { return false }
        let centre = project.framePoint(of: target, pictureX: head.centerX, pictureY: head.centerY, at: first.time)
        let dx = xs[0].value - centre.x, dy = ys[0].value - centre.y
        let size = project.pictureSize(of: target), fit = project.fitScale(of: target)
        var samples = [TrackSample]()
        for i in probes.indices {
            let probe = probes[i], n = i - probes.startIndex
            let source = target.sourceTime(at: probe.time)
            guard target.id == probe.target?.id, var box = heads[i],
                  target.timelineTime(atSource: source) == probe.time else { return false }
            let pose = target.transform(at: probe.time)
            guard pose.scale > 0 else { return false }
            let angle = pose.rotation * .pi / 180
            let x = (xs[n].value - dx - pose.x) * Double(project.settings.width)
            let y = (ys[n].value - dy - pose.y) * Double(project.settings.height)
            box.centerX = (x * cos(angle) + y * sin(angle)) / (size.width * fit.x * pose.scale)
            box.centerY = (y * cos(angle) - x * sin(angle)) / (size.height * fit.y * pose.scale)
            guard box.centerX.isFinite, box.centerY.isFinite else { return false }
            samples.append(TrackSample(time: source, box: box))
        }
        let index = first.caption
        let cue = project.tracks[track].clips[index]
        // The attachment reads this position to set its anchor offset. Keep
        // bottom centre as the base position if the editor clears the keys.
        project.tracks[track].clips[index].transform.x = xs[0].value
        project.tracks[track].clips[index].transform.y = ys[0].value
        defer { project.tracks[track].clips[index].transform = cue.transform }
        try project.attach(cue.id, to: TrackedPath(samples), of: target.id, anchor: first.time)
        return true
    }

    /// An attachment with intervening losses needs explicit bottom-centre
    /// keys. Like Project.attach, store positions on the title's source clock.
    /// Preserve the words, colours, all other animation and speaker labels.
    static func apply(_ plan: Plan, to project: Project, observations: [PictureBox?],
                      carryAfterLoss: Bool = true,
                      width: (TitleContent) -> Double) throws -> (project: Project, followed: Int, sourceIDs: Set<UUID>) {
        try Task.checkCancellation()
        let probes = plan.probes
        let clips = project.tracks[plan.track].clips
        let raw = probes.indices.map { i -> Point? in
            guard i < observations.count, let head = observations[i] else { return nil }
            return point(head, probe: probes[i], project: project)
        }
        func continuous(_ i: Int, _ j: Int) -> Bool {
            guard probes.indices.contains(j), let target = probes[i].target,
                  target.id == probes[j].target?.id,
                  abs((probes[i].time - probes[j].time).seconds) <= 0.28 else { return false }
            let a = clips[probes[i].caption], b = clips[probes[j].caption]
            return a.id == b.id || ((a.end == b.start || b.end == a.start)
                && a.title?.words.first?.speaker == b.title?.words.first?.speaker)
        }
        func nearby(_ a: Point, _ b: Point) -> Bool {
            abs(a.x - b.x) < 0.17 && abs(a.y - b.y) < 0.20
        }
        // Reject an isolated detection or an implausible jump across a
        // camera cut. Smooth within the shot only, without lag on a pan.
        let smooth = probes.indices.map { i -> Point? in
            guard let p = raw[i] else { return nil }
            var x = 2 * p.x, y = 2 * p.y, weight = 2.0
            for j in [i - 1, i + 1] where continuous(i, j) {
                guard let q = raw[j], nearby(p, q) else { continue }
                x += q.x
                y += q.y
                weight += 1
            }
            guard weight > 2 else { return nil }
            return Point(x: x / weight, y: min(p.y + 0.012, y / weight))
        }
        // A longer phrase needs more space on the same side of a stationary
        // head. Approach its safe area before the words change, then release
        // gradually. Never carry a width constraint into a different shot or
        // speaker, or across a period with no reliable detection.
        var room = [Double](repeating: 0, count: probes.count)
        var widths: [Int: Double] = [:]
        for i in probes.indices where smooth[i] != nil {
            let index = probes[i].caption
            guard let title = clips[index].title else { continue }
            let measured = widths[index] ?? width(title)
            widths[index] = measured
            room[i] = max(0, 0.46 - measured * 0.53)
        }
        func approach(_ i: Int, from j: Int) {
            guard continuous(i, j), let p = smooth[i], let q = smooth[j], nearby(p, q) else { return }
            let step = probes[i].caption == probes[j].caption ? 0.75 * abs((probes[i].time - probes[j].time).seconds) : 0
            room[i] = min(room[i], room[j] + step)
        }
        for i in probes.indices { approach(i, from: i - 1) }
        for i in probes.indices.reversed() { approach(i, from: i + 1) }

        // Match Core attachment's linear key reduction, preserving the exact
        // keys either side of any eased return or hard camera cut.
        func reduced(_ keys: [Keyframe]) -> [Keyframe] {
            guard keys.allSatisfy({ $0.easing == .linear }) else { return keys }
            return KeyframeReducer.reduce(keys.map { ($0.time, $0.value) }, tolerance: Project.trackTolerance / 2)
        }
        var sourceIDs = Set<UUID>()
        var updated = project
        var followed = 0
        var i = 0
        while i < probes.count {
            try Task.checkCancellation()
            let first = i, index = probes[i].caption, cue = clips[index]
            while i < probes.count, probes[i].caption == index { i += 1 }
            guard let title = cue.title else { continue }
            let hasSubject = smooth[first..<i].contains { $0 != nil }
            let carry = carryAfterLoss && continuous(first, first - 1) && smooth[first - 1] != nil
                && smooth[first] == nil && i - first > 1
            guard hasSubject || carry else { continue }
            if carry { room[first] = max(0, 0.46 - (widths[index] ?? width(title)) * 0.53) }
            let home = Point(x: cue.transform.x, y: cue.transform.y)
            var xs: [Keyframe] = [], ys: [Keyframe] = []
            for j in first..<i {
                let here = j == first && carry ? smooth[first - 1] : smooth[j]
                let p = here ?? home
                let at = cue.sourceTime(at: probes[j].time)
                let easing: Easing
                // A stacked picture or transition can occupy an entire
                // segment with only one home probe. Never ease through it
                // toward a subject that is not yet visible.
                if j + 1 < i, !continuous(j, j + 1) {
                    easing = .hold
                } else if j + 1 < i, let here, let next = smooth[j + 1], !nearby(here, next) {
                    easing = .hold
                } else if j + 1 < i, (here == nil) != (smooth[j + 1] == nil) {
                    easing = .easeInOut
                } else {
                    easing = .linear
                }
                let x = here == nil ? home.x : max(-room[j], min(room[j], p.x))
                xs.append(Keyframe(time: at, value: x, easing: easing))
                ys.append(Keyframe(time: at, value: p.y, easing: easing))
            }
            // Only fresh, forward title clips are generated by Auto captions.
            // Do not overwrite an existing custom or non-injective time map.
            guard zip(xs, xs.dropFirst()).allSatisfy({ $0.time < $1.time }) else { continue }
            if hasSubject { followed += 1 }
            for j in first..<i where smooth[j] != nil {
                if let mediaID = probes[j].target?.mediaID { sourceIDs.insert(mediaID) }
            }
            if smooth[first..<i].allSatisfy({ $0 != nil }),
               try attach(probes[first..<i], heads: observations, xs: xs, ys: ys, track: plan.track, in: &updated) {
                continue
            }
            // A camera cut, lost subject or a non-invertible retime needs
            // explicit holds or eased returns on the caption's own clock.
            updated.tracks[plan.track].clips[index].keyframes.x = reduced(xs)
            updated.tracks[plan.track].clips[index].keyframes.y = reduced(ys)
        }
        return (updated, followed, sourceIDs)
    }
}
