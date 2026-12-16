import Foundation

// The keyframe graph for the screens (Premiere's Effect Controls graph): samples of the value and speed graphs of
// any keyframed number of a clip, its keyframes with their handles in graph space, and the edits made there. Times
// given to and returned by these are TIMELINE times; keyframes are found within half a frame of them. Every edit
// works on a copy (a failed one changes nothing) and is one undo step through `History` / `EditorModel.edit`.

/// Any keyframed number of a clip.
public enum KeyframedProperty: Hashable, Sendable {
    case clip(ClipProperty)
    case effect(UUID, parameter: String)
    case audioEffect(UUID, parameter: String)
    case mask(UUID, MaskParameter)
    case shape(UUID, GraphicParameter)
    /// The creative look's intensity.
    case lutIntensity
    /// A number of the colour correction (ColorKeyframes.swift).
    case color(ColorParameter)
}

/// One point of the graph.
public struct KeyframeGraphSample: Hashable, Sendable {
    /// Timeline time.
    public var time: Time
    /// The value there (inside the setting's range, as it plays); along a motion path: the distance travelled.
    public var value: Double
    /// How fast it changes, value units per second of TIMELINE time (the speed graph).
    public var speed: Double

    public init(time: Time, value: Double, speed: Double) { self.time = time; self.value = value; self.speed = speed }
}

/// A handle of a keyframe in graph space.
public struct KeyframeGraphHandle: Hashable, Sendable {
    /// Where its end is: timeline time and value (may be past the setting's range).
    public var time: Time
    public var value: Double
    /// Its speed, value units per second of timeline time, and influence 0…1 (for the speed graph and a dialog).
    public var speed: Double
    public var influence: Double

    public init(time: Time, value: Double, speed: Double, influence: Double) {
        self.time = time; self.value = value; self.speed = speed; self.influence = influence
    }
}

/// A keyframe as the graph shows it.
public struct KeyframeGraphKey: Hashable, Sendable {
    /// Timeline time: pass it back to the edits.
    public var time: Time
    public var sourceTime: Time
    public var value: Double
    /// Its menu item; nil for a mix no item gives.
    public var interpolation: KeyframeInterpolation?
    public var mode: HandleMode
    /// Only for Bézier sides with a keyframe on that side.
    public var inHandle: KeyframeGraphHandle?
    public var outHandle: KeyframeGraphHandle?
    /// A roving point of a motion path (its time is worked out).
    public var roving: Bool
}

public struct KeyframeGraph: Hashable, Sendable {
    /// In time order; the requested count evenly over the range plus every keyframe in it (and the moment before a
    /// hold's jump), so lines between them draw the curve with its jumps upright.
    public var samples: [KeyframeGraphSample]
    public var keyframes: [KeyframeGraphKey]
    /// Lowest to highest of the samples and handles (value) and of the samples (speed), for fitting the view.
    public var valueBounds: ClosedRange<Double>
    public var speedBounds: ClosedRange<Double>
    /// Position X along a motion path: values are the distance along the path (frame heights), as After Effects
    /// shows a spatial property's speed graph; the X and Y values themselves are in `motionPath(of:)`.
    public var showsPathDistance: Bool
}

/// Keyframes copied from a graph, pasted keeping their spacing.
public struct KeyframeClipboard: Hashable, Codable, Sendable {
    /// Times from the first copied keyframe, in TIMELINE time (so they paste with the same rhythm on screen).
    public var keyframes: [Keyframe]

    public init(keyframes: [Keyframe]) { self.keyframes = keyframes }
    public var isEmpty: Bool { keyframes.isEmpty }
}

/// The motion path for drawing it over the picture.
public struct MotionPathGraph: Hashable, Sendable {
    public struct Point: Hashable, Sendable {
        /// Timeline time.
        public var time: Time
        public var position: PathPoint
        /// Where the tangent handles end (point + tangent); equal to `position` for a corner.
        public var inHandle: PathPoint
        public var outHandle: PathPoint
        public var interpolation: SpatialInterpolation
        public var roving: Bool
    }
    public var points: [Point]
    /// The curve, `count` points evenly along its parameter, for a line.
    public var curve: [PathPoint]
    /// Where the clip is on each frame between the first and last keyframe: dots closer together where it moves
    /// slower, as Premiere and After Effects draw them.
    public var frameDots: [PathPoint]
    /// Total length, frame heights.
    public var length: Double
    public var constantSpeed: Bool
}

// MARK: - Reading and writing any keyframed number

/// What an edit of a clip's keyframes needs to know: the clip, the value range and how near a time finds a keyframe.
struct KeyframeEditContext {
    let clip: Clip
    let range: ClosedRange<Double>
    /// Half a timeline frame in source time.
    let tolerance: Time

    /// The indices of the keyframes at timeline times (each within `tolerance`; times with none are skipped).
    func indices(_ keys: [Keyframe], at times: [Time]) -> [Int] {
        var out: [Int] = []
        for t in times {
            let source = clip.sourceTime(at: t)
            let near = keys.indices.min { abs((keys[$0].time - source).flicks) < abs((keys[$1].time - source).flicks) }
            if let i = near, abs((keys[i].time - source).flicks) < tolerance.flicks, !out.contains(i) { out.append(i) }
        }
        return out.sorted()
    }
}

extension Project {
    /// A keyframed number's keyframes, range and plain value on a clip. Throws when the effect, mask, shape or look
    /// is gone.
    func keyframeList(_ property: KeyframedProperty, of clip: Clip) throws
        -> (keys: [Keyframe], range: ClosedRange<Double>, fallback: Double) {
        switch property {
        case let .clip(p):
            return (clip.keyframes[p], p.range, clip.staticValue(of: p))
        case let .effect(id, key):
            guard let e = clip.effects.first(where: { $0.id == id }) else { throw EditError.noSuchEffect }
            guard let p = e.kind.parameter(key) else { throw EditError.outOfRange }
            let a = e.parameters[key] ?? Animatable(value: p.defaultValue)
            return (a.keyframes, p.range, a.value)
        case let .audioEffect(id, key):
            guard let e = clip.audioEffects.first(where: { $0.id == id }) else { throw EditError.noSuchEffect }
            guard let p = e.kind.parameter(key) else { throw EditError.outOfRange }
            let a = e.parameters[key] ?? Animatable(value: p.defaultValue)
            return (a.keyframes, p.range, a.value)
        case let .mask(id, p):
            guard let m = clip.masks.first(where: { $0.id == id }) else { throw EditError.noSuchMask }
            return (m[p].keyframes, p.range, m[p].value)
        case let .shape(id, p):
            guard let g = clip.graphic else { throw GraphicError.notAGraphic }
            guard let s = g.shapes.first(where: { $0.id == id }) else { throw GraphicError.noSuchShape }
            let a = s.parameters[p.rawValue] ?? Animatable(value: p.defaultValue)
            return (a.keyframes, p.range, a.value)
        case .lutIntensity:
            guard let lut = clip.color.lut else { throw EditError.outOfRange }
            return (lut.intensityKeyframes, 0...1, lut.intensity)
        case let .color(p):
            return (clip.color.keyframes[p] ?? [], p.range, p.value(in: clip.color))
        }
    }

    /// Changes a keyframed number's keyframes on a clip (not on a locked track). Values are kept inside the range,
    /// the list sorted with no time twice (else `outOfRange`), automatic handles worked out again and a motion
    /// path kept in step. With `timing`, Position X and Y on a motion path give the path's distance keys
    /// (`pathDistanceKeys`), whose number and values must stay as they are.
    mutating func changeKeyframes(_ property: KeyframedProperty, of clipID: UUID, timing: Bool = false,
                                  _ body: (inout [Keyframe], KeyframeEditContext) throws -> Void) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var clip = tracks[at.track].clips[at.clip]
        if case let .clip(p) = property, p.isPicture, tracks[at.track].kind != .video { throw EditError.wrongTrackKind }
        let tolerance = Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed)
        if timing, case let .clip(p) = property, p == .x || p == .y, var keys = clip.keyframes.pathDistanceKeys() {
            let before = keys
            try body(&keys, KeyframeEditContext(clip: clip, range: 0...Double.greatestFiniteMagnitude, tolerance: tolerance))
            guard keys.count == before.count, zip(keys, before).allSatisfy({ $0.value == $1.value }),
                  zip(keys, keys.dropFirst()).allSatisfy({ $0.time < $1.time }) else { throw EditError.outOfRange }
            keys.resolveHandles()
            clip.keyframes.applyPathTiming(keys)
            clip.syncMotionPath()
            tracks[at.track].clips[at.clip] = clip
            return
        }
        let list = try keyframeList(property, of: clip)
        var keys = list.keys
        try body(&keys, KeyframeEditContext(clip: clip, range: list.range, tolerance: tolerance))
        for i in keys.indices {
            guard keys[i].value.isFinite else { throw EditError.outOfRange }
            keys[i].value = min(max(keys[i].value, list.range.lowerBound), list.range.upperBound)
        }
        guard zip(keys, keys.dropFirst()).allSatisfy({ $0.time < $1.time }) else { throw EditError.outOfRange }
        if keys.usesHandles {
            for i in keys.indices { keys.giveHandles(at: i) }
            keys.resolveHandles()
        }
        try write(keys, to: property, of: &clip)
        if case let .clip(p) = property, p == .x || p == .y { clip.syncMotionPath() }
        tracks[at.track].clips[at.clip] = clip
    }

    private func write(_ keys: [Keyframe], to property: KeyframedProperty, of clip: inout Clip) throws {
        switch property {
        case let .clip(p):
            clip.keyframes[p] = keys
        case let .effect(id, key):
            guard let e = clip.effects.firstIndex(where: { $0.id == id }),
                  let p = clip.effects[e].kind.parameter(key) else { throw EditError.noSuchEffect }
            var a = clip.effects[e].parameters[key] ?? Animatable(value: p.defaultValue)
            a.keyframes = keys
            clip.effects[e].parameters[key] = a
        case let .audioEffect(id, key):
            guard let e = clip.audioEffects.firstIndex(where: { $0.id == id }),
                  let p = clip.audioEffects[e].kind.parameter(key) else { throw EditError.noSuchEffect }
            var a = clip.audioEffects[e].parameters[key] ?? Animatable(value: p.defaultValue)
            a.keyframes = keys
            clip.audioEffects[e].parameters[key] = a
        case let .mask(id, p):
            guard let m = clip.masks.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchMask }
            clip.masks[m][p].keyframes = keys
        case let .shape(id, p):
            guard let s = clip.graphic?.shapes.firstIndex(where: { $0.id == id }) else { throw GraphicError.noSuchShape }
            var a = clip.graphic!.shapes[s].parameters[p.rawValue] ?? Animatable(value: p.defaultValue)
            a.keyframes = keys
            clip.graphic!.shapes[s].parameters[p.rawValue] = a
        case .lutIntensity:
            guard clip.color.lut != nil else { throw EditError.outOfRange }
            clip.color.lut!.intensityKeyframes = keys
        case let .color(p):
            clip.color.keyframes[p] = keys.isEmpty ? nil : keys
        }
    }

    /// The indices of the keyframes at timeline times (each within half a frame; times with none are skipped).
    func keyframeIndices(_ keys: [Keyframe], of clip: Clip, at times: [Time]) -> [Int] {
        KeyframeEditContext(clip: clip, range: 0...0, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
            .indices(keys, at: times)
    }

    /// Source seconds per timeline second at a timeline time (negative when reversed, 0 on a freeze frame).
    func sourceRate(of clip: Clip, at time: Time) -> Double {
        if clip.freeze { return 0 }
        if !clip.isRemapped { return clip.speed }
        let h = Time(seconds: 0.001)
        let a = max(clip.start, time - h), b = min(clip.end, time + h)
        guard b > a else { return clip.speed }
        return Double((clip.sourceTime(at: b) - clip.sourceTime(at: a)).flicks) / Double((b - a).flicks)
    }
}

// MARK: - The graph

extension Project {
    /// The value and speed graphs of a keyframed number of a clip over a timeline range (`count` even samples, at
    /// least 2, plus the keyframes), with its keyframes and their handles. Throws when the clip, effect, mask,
    /// shape or look is gone.
    public func graphSamples(property: KeyframedProperty, clip clipID: UUID, range: TimeRange,
                             count: Int) throws -> KeyframeGraph {
        guard let at = locate(clipID) else { throw EditError.noSuchClip }
        let clip = tracks[at.track].clips[at.clip]
        let list = try keyframeList(property, of: clip)
        let path = clip.keyframes.followsMotionPath
        let isDistance = path && property == .clip(.x)
        let componentY = path && property == .clip(.y)
        let keys = isDistance ? clip.keyframes.pathDistanceKeys()! : list.keys
        let clampRange = isDistance ? -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude : list.range

        // Sample times.
        let n = max(2, count)
        var times: [Time] = (0..<n).map { range.start + range.duration.scaled(by: Double($0) / Double(n - 1)) }
        for (i, k) in keys.enumerated() {
            let t = clip.timelineTime(atSource: k.time)
            if t >= range.start, t <= range.end { times.append(t) }
            // Just before a hold's jump.
            if i + 1 < keys.count, CurveSegment(k, keys[i + 1]).hold {
                let next = clip.timelineTime(atSource: keys[i + 1].time)
                let before = next - Time(flicks: next > t ? 1 : -1)
                if before >= range.start, before <= range.end { times.append(before) }
            }
        }
        times = Array(Set(times)).sorted()

        func value(_ t: Time) -> Double {
            if componentY { return clip.value(of: .y, at: t) }
            if keys.isEmpty { return list.fallback }
            let v = Keyframe.value(keys, at: clip.sourceTime(at: t), fallback: list.fallback)
            return min(max(v, clampRange.lowerBound), clampRange.upperBound)
        }
        func speed(_ t: Time) -> Double {
            if componentY {
                let h = Time(seconds: 0.001)
                return (clip.value(of: .y, at: t + h) - clip.value(of: .y, at: t - h)) / (2 * h.seconds)
            }
            let source = clip.sourceTime(at: t)
            let raw = Keyframe.value(keys, at: source, fallback: list.fallback)
            // Held at the range's edge: not moving.
            if raw < clampRange.lowerBound || raw > clampRange.upperBound { return 0 }
            return Keyframe.slope(keys, at: source) * sourceRate(of: clip, at: t)
        }
        let samples = times.map { KeyframeGraphSample(time: $0, value: value($0), speed: speed($0)) }

        // Keyframes and handles.
        let full = keys.withHandles()
        var graphKeys: [KeyframeGraphKey] = []
        for (i, k) in full.enumerated() where !componentY {
            let t = k.temporal!
            let at = clip.timelineTime(atSource: k.time)
            let rate = sourceRate(of: clip, at: at)
            func handle(_ side: KeyframeHandleSide) -> KeyframeGraphHandle? {
                let other = side == .incoming ? i - 1 : i + 1
                guard full.indices.contains(other) else { return nil }
                let h = side == .incoming ? t.inHandle : t.outHandle
                guard (side == .incoming ? t.incoming : t.outgoing) == .bezier else { return nil }
                let span = (full[other].time - k.time).seconds   // negative on the incoming side
                let dt = span * h.influence
                let source = k.time + Time(seconds: dt)
                return KeyframeGraphHandle(time: clip.timelineTime(atSource: source), value: k.value + h.speed * dt,
                                           speed: h.speed * rate, influence: h.influence)
            }
            graphKeys.append(KeyframeGraphKey(time: at, sourceTime: k.time, value: k.value,
                                              interpolation: t.interpolation, mode: t.mode,
                                              inHandle: handle(.incoming), outHandle: handle(.outgoing),
                                              roving: isDistance && clip.keyframes.x.indices.contains(i)
                                                  && clip.keyframes.x[i].spatial?.roving == true))
        }
        if componentY {
            graphKeys = clip.keyframes.y.map {
                KeyframeGraphKey(time: clip.timelineTime(atSource: $0.time), sourceTime: $0.time, value: $0.value,
                                 interpolation: nil, mode: .broken, inHandle: nil, outHandle: nil, roving: false)
            }
        }
        var values = samples.map(\.value)
        for k in graphKeys { values += [k.inHandle?.value, k.outHandle?.value].compactMap { $0 } }
        let speeds = samples.map(\.speed)
        return KeyframeGraph(samples: samples, keyframes: graphKeys,
                             valueBounds: (values.min() ?? 0)...(values.max() ?? 0),
                             speedBounds: (speeds.min() ?? 0)...(speeds.max() ?? 0),
                             showsPathDistance: isDistance)
    }

    /// Every keyframe of a keyframed number, as timeline times (select all).
    public func keyframeTimes(_ property: KeyframedProperty, of clipID: UUID) throws -> [Time] {
        guard let at = locate(clipID) else { throw EditError.noSuchClip }
        let clip = tracks[at.track].clips[at.clip]
        return try keyframeList(property, of: clip).keys.map { clip.timelineTime(atSource: $0.time) }.sorted()
    }
}

// MARK: - Graph edits

extension Project {
    /// Moves keyframes (found at timeline times) by a time (put on the frame grid) and a value change (kept in
    /// range). They must stay inside the clip and can't pass or land on a keyframe that isn't moving
    /// (`outOfRange`). On a motion path Position X and Y keyframes move together, and Position X's value can't be
    /// changed here (its graph is the distance along the path). Returns the keyframes' new timeline times.
    @discardableResult
    public mutating func moveKeyframes(_ property: KeyframedProperty, of clipID: UUID, at times: [Time],
                                       by offset: Time, valueBy delta: Double = 0) throws -> [Time] {
        guard delta.isFinite else { throw EditError.outOfRange }
        let step = settings.frameRate.snap(offset)
        let at = try located(clipID)
        let original = tracks[at.track].clips[at.clip]
        // In slow motion the inverse of a rounded source time can land a few flicks outside
        // the trim. Resolve only exact source endpoints, leaving a freeze at its usual start.
        let first = original.sourceTime(at: original.start), last = original.sourceTime(at: original.end)
        func timeline(_ source: Time) -> Time {
            if first != last {
                if source == first { return original.start }
                if source == last { return original.end }
            }
            return original.timelineTime(atSource: source)
        }
        let path = original.keyframes.followsMotionPath
        let isPathPosition = path && (property == .clip(.x) || property == .clip(.y))
        if isPathPosition, property == .clip(.x), delta != 0 { throw EditError.outOfRange }
        var moved: [Time] = []
        func move(_ keys: inout [Keyframe], _ c: KeyframeEditContext, valueBy delta: Double) throws {
            let clip = c.clip, tolerance = c.tolerance
            let picked = c.indices(keys, at: times)
            guard !picked.isEmpty else { return }
            var out = keys
            for i in picked {
                let t = timeline(keys[i].time) + step
                guard t >= clip.start, t <= clip.end else { throw EditError.outOfRange }
                out[i].time = clip.sourceTime(at: t)
                out[i].value += delta
            }
            let still = Set(keys.indices).subtracting(picked)
            for i in picked where still.contains(where: { abs((keys[$0].time - out[i].time).flicks) < tolerance.flicks }) {
                throw EditError.outOfRange
            }
            // Order kept: nothing passes another.
            guard zip(out, out.dropFirst()).allSatisfy({ $0.time < $1.time }) else { throw EditError.outOfRange }
            keys = out
            moved = picked.map { timeline(out[$0].time) }
        }
        if isPathPosition {
            // The times on the path's distance keys (moves X and Y), the value on Y.
            // Both or neither: on a copy.
            var copy = self
            if delta != 0 {
                try copy.changeKeyframes(.clip(.y), of: clipID) { keys, c in
                    let picked = c.indices(keys, at: times)
                    for i in picked { keys[i].value += delta }
                }
            }
            if step != .zero {
                try copy.changeKeyframes(.clip(.x), of: clipID, timing: true) { keys, c in
                    try move(&keys, c, valueBy: 0)
                }
            } else {
                let clip = tracks[at.track].clips[at.clip]
                moved = keyframeIndices(clip.keyframes.x, of: clip, at: times).map { timeline(clip.keyframes.x[$0].time) }
            }
            self = copy
            return moved
        }
        try changeKeyframes(property, of: clipID) { keys, c in try move(&keys, c, valueBy: delta) }
        return moved
    }

    /// Sets the interpolation of keyframes (found at timeline times) at once. Keyframes without handles get them
    /// (the curve as it was). On a motion path, Position X and Y's timing is the path's.
    public mutating func setKeyframeInterpolation(_ kind: KeyframeInterpolation, _ property: KeyframedProperty,
                                                  of clipID: UUID, at times: [Time]) throws {
        try changeKeyframes(property, of: clipID, timing: true) { keys, c in
            let picked = c.indices(keys, at: times)
            guard !picked.isEmpty else { return }
            if !keys.usesHandles { keys = keys.withHandles() }
            for i in picked { keys.setInterpolation(kind, at: i) }
        }
    }

    /// Drags a keyframe's handle to a point of the value graph (timeline time, value). Its influence is how far
    /// the point is into the stretch on that side (0.001…1), its speed the slope to it. A continuous or auto
    /// keyframe turns its other handle with it (auto becomes continuous) unless `breakHandles` (the modifier key
    /// that breaks them in Premiere).
    public mutating func setKeyframeHandle(_ property: KeyframedProperty, of clipID: UUID, at time: Time,
                                           side: KeyframeHandleSide, toTime handleTime: Time, value: Double,
                                           breakHandles: Bool = false) throws {
        guard value.isFinite else { throw EditError.outOfRange }
        try changeKeyframes(property, of: clipID, timing: true) { keys, c in
            let clip = c.clip
            guard let i = c.indices(keys, at: [time]).first else { return }
            let other = side == .incoming ? i - 1 : i + 1
            guard keys.indices.contains(other) else { throw EditError.outOfRange }
            let span = (keys[other].time - keys[i].time).seconds
            let t = handleTime.clamped(clip.start, clip.end)
            let offset = (clip.sourceTime(at: t) - keys[i].time).seconds
            // A point on the wrong side counts as at the keyframe.
            let along = span != 0 ? max(offset / span, 0) : 0
            let influence = min(max(along, 0.001), 1)
            let dt = span * influence
            let old = (keys[i].temporal ?? keys.withHandles()[i].temporal!)
            let speed = along > 0.0005 && dt != 0 ? (value - keys[i].value) / (span * along)
                : (side == .incoming ? old.inHandle.speed : old.outHandle.speed)
            keys.setHandle(side, at: i, to: TemporalHandle(speed: speed, influence: influence), breaking: breakHandles)
        }
    }

    /// Sets a keyframe's handle by numbers (Premiere's and After Effects' keyframe velocity dialog): speed in value
    /// units per second of TIMELINE time, influence 0…1.
    public mutating func setKeyframeHandle(_ property: KeyframedProperty, of clipID: UUID, at time: Time,
                                           side: KeyframeHandleSide, speed: Double, influence: Double,
                                           breakHandles: Bool = false) throws {
        guard speed.isFinite, influence.isFinite else { throw EditError.outOfRange }
        let rate: Double = try {
            let at = try located(clipID)
            let clip = tracks[at.track].clips[at.clip]
            return sourceRate(of: clip, at: settings.frameRate.snap(time).clamped(clip.start, clip.end))
        }()
        guard rate != 0 else { throw EditError.outOfRange }
        try changeKeyframes(property, of: clipID, timing: true) { keys, c in
            guard let i = c.indices(keys, at: [time]).first else { return }
            keys.setHandle(side, at: i, to: TemporalHandle(speed: speed / rate, influence: influence), breaking: breakHandles)
        }
    }

    /// Copies keyframes (found at timeline times) with their curves, timed from the first of them.
    public func copyKeyframes(_ property: KeyframedProperty, of clipID: UUID, at times: [Time]) throws -> KeyframeClipboard {
        guard let at = locate(clipID) else { throw EditError.noSuchClip }
        let clip = tracks[at.track].clips[at.clip]
        let keys = try keyframeList(property, of: clip).keys
        let picked = keyframeIndices(keys, of: clip, at: times)
        guard !picked.isEmpty else { return KeyframeClipboard(keyframes: []) }
        // A copy keeps the handles it had; without, the easing (each picked one's own stretch).
        var out = picked.map { i -> Keyframe in
            var k = keys[i]
            k.time = clip.timelineTime(atSource: k.time)
            if property != .clip(.x) { k.spatial = nil }
            return k
        }
        out.sort { $0.time < $1.time }
        let first = out[0].time
        for i in out.indices { out[i].time = out[i].time - first }
        return KeyframeClipboard(keyframes: out)
    }

    /// Pastes copied keyframes into a keyframed number of a clip with the first at a timeline time (on the frame
    /// grid), the rest at their spacing; ones that would land outside the clip are left out, ones at a keyframe's
    /// time replace it. Values are kept inside the range. Returns their timeline times.
    @discardableResult
    public mutating func pasteKeyframes(_ board: KeyframeClipboard, into property: KeyframedProperty, of clipID: UUID,
                                        at time: Time) throws -> [Time] {
        guard !board.isEmpty else { throw EditError.nothingToPaste }
        let base = settings.frameRate.snap(time)
        var pasted: [Time] = []
        try changeKeyframes(property, of: clipID) { keys, c in
            let clip = c.clip, range = c.range, tolerance = c.tolerance
            let handles = keys.usesHandles || board.keyframes.contains { $0.temporal != nil }
            if handles, !keys.usesHandles { keys = keys.withHandles() }
            for var k in board.keyframes {
                let t = base + k.time
                guard t >= clip.start, t <= clip.end, k.value.isFinite else { continue }
                k.time = clip.sourceTime(at: t)
                k.value = min(max(k.value, range.lowerBound), range.upperBound)
                if property != .clip(.x) { k.spatial = nil }
                keys.removeAll { abs(($0.time - k.time).flicks) < tolerance.flicks }
                keys.append(k)
                keys.sort { $0.time < $1.time }
                pasted.append(t)
            }
            if handles {
                // Pasted ones without handles get them from their easing.
                for i in keys.indices where keys[i].temporal == nil { keys.giveHandles(at: i) }
            }
            var unique: [Keyframe] = []
            for k in keys where unique.last?.time != k.time { unique.append(k) }
            keys = unique
        }
        return pasted.sorted()
    }
}

// MARK: - Motion path edits

extension Project {
    private mutating func changePath(_ clipID: UUID, _ body: (inout Clip, KeyframeEditContext) throws -> Void) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        var clip = tracks[at.track].clips[at.clip]
        let context = KeyframeEditContext(clip: clip, range: ClipProperty.x.range,
                                          tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        try body(&clip, context)
        clip.syncMotionPath()
        tracks[at.track].clips[at.clip] = clip
    }

    /// Turns the motion path on (the position follows a smooth curve through its keyframes; Position X and Y get
    /// keyframes at the same times; the timing keeps each stretch's easing) or off (X and Y animate on their own
    /// again, both with the path's easing).
    public mutating func setMotionPath(_ on: Bool, of clipID: UUID) throws {
        let aspect = Double(settings.width) / Double(max(1, settings.height))
        try changePath(clipID) { clip, c in
            if on {
                if clip.keyframes.motionPath == nil {
                    clip.keyframes.motionPath = MotionPathSettings(aspect: aspect)
                    // Handles in X's units mean nothing along the path: the timing starts from the easing.
                    for i in clip.keyframes.x.indices { clip.keyframes.x[i].temporal = nil }
                } else {
                    clip.keyframes.motionPath?.aspect = MotionPathSettings(aspect: aspect).aspect
                }
            } else {
                guard clip.keyframes.motionPath != nil else { return }
                clip.keyframes.motionPath = nil
                let shared = clip.keyframes.x.count == clip.keyframes.y.count
                for i in clip.keyframes.x.indices {
                    clip.keyframes.x[i].spatial = nil; clip.keyframes.x[i].temporal = nil
                    if shared { clip.keyframes.y[i].easing = clip.keyframes.x[i].easing; clip.keyframes.y[i].temporal = nil }
                }
            }
        }
    }

    /// Sets how the path goes through points (found at timeline times).
    public mutating func setSpatialInterpolation(_ kind: SpatialInterpolation, of clipID: UUID, at times: [Time]) throws {
        try changePath(clipID) { clip, c in
            guard clip.keyframes.motionPath != nil else { throw EditError.outOfRange }
            clip.syncMotionPath()
            guard let g = PathGeometry(clip.keyframes) else { return }
            for i in c.indices(clip.keyframes.x, at: times) {
                var s = clip.keyframes.x[i].spatial ?? SpatialTangents()
                if kind == .bezier || kind == .continuousBezier, s.interpolation == .linear {
                    // From a corner: start from the smooth tangents.
                    let t = g.autoTangents(i)
                    s.inX = t.in.x; s.inY = t.in.y; s.outX = t.out.x; s.outY = t.out.y
                }
                if kind == .continuousBezier { Self.alignTangents(&s, keeping: .outgoing) }
                s.interpolation = kind
                clip.keyframes.x[i].spatial = SpatialTangents(interpolation: s.interpolation, inX: s.inX, inY: s.inY,
                                                              outX: s.outX, outY: s.outY, roving: s.roving)
            }
        }
    }

    /// Makes the in tangent point straight away from the out one (or the other way), each keeping its length.
    static func alignTangents(_ s: inout SpatialTangents, keeping side: KeyframeHandleSide) {
        let (kx, ky, ox, oy) = side == .outgoing ? (s.outX, s.outY, s.inX, s.inY) : (s.inX, s.inY, s.outX, s.outY)
        let kept = (kx * kx + ky * ky).squareRoot(), other = (ox * ox + oy * oy).squareRoot()
        guard kept > 0 else { return }
        let length = other > 0 ? other : kept
        let nx = -kx / kept * length, ny = -ky / kept * length
        if side == .outgoing { s.inX = nx; s.inY = ny } else { s.outX = nx; s.outY = ny }
    }

    /// Drags a path point's tangent handle so its end is at a place (position units). A continuous or auto point
    /// turns the other tangent with it (auto becomes continuous) unless `breakTangents`; a corner or a Bézier point
    /// moves this one alone (a corner becomes Bézier).
    public mutating func setMotionPathTangent(of clipID: UUID, at time: Time, side: KeyframeHandleSide,
                                              to handle: PathPoint, breakTangents: Bool = false) throws {
        guard handle.x.isFinite, handle.y.isFinite else { throw EditError.outOfRange }
        try changePath(clipID) { clip, c in
            guard clip.keyframes.motionPath != nil else { throw EditError.outOfRange }
            clip.syncMotionPath()
            guard let i = c.indices(clip.keyframes.x, at: [time]).first,
                  clip.keyframes.y.indices.contains(i) else { return }
            let p = PathPoint(x: clip.keyframes.x[i].value, y: clip.keyframes.y[i].value)
            var s = clip.keyframes.x[i].spatial ?? SpatialTangents()
            if s.interpolation == .linear { s.inX = 0; s.inY = 0; s.outX = 0; s.outY = 0 }
            let v = handle - p
            if side == .incoming { s.inX = v.x; s.inY = v.y } else { s.outX = v.x; s.outY = v.y }
            if breakTangents || s.interpolation == .bezier || s.interpolation == .linear {
                s.interpolation = .bezier
            } else {
                s.interpolation = .continuousBezier
                Self.alignTangents(&s, keeping: side)
            }
            clip.keyframes.x[i].spatial = SpatialTangents(interpolation: s.interpolation, inX: s.inX, inY: s.inY,
                                                          outX: s.outX, outY: s.outY, roving: s.roving)
        }
    }

    /// Moves a point of the motion path (its Position X and Y keyframe values, kept in range).
    public mutating func moveMotionPathPoint(of clipID: UUID, at time: Time, to point: PathPoint) throws {
        guard point.x.isFinite, point.y.isFinite else { throw EditError.outOfRange }
        try changePath(clipID) { clip, c in
            guard clip.keyframes.motionPath != nil else { throw EditError.outOfRange }
            clip.syncMotionPath()
            guard let i = c.indices(clip.keyframes.x, at: [time]).first,
                  clip.keyframes.y.indices.contains(i) else { return }
            clip.keyframes.x[i].value = min(max(point.x, ClipProperty.x.range.lowerBound), ClipProperty.x.range.upperBound)
            clip.keyframes.y[i].value = min(max(point.y, ClipProperty.y.range.lowerBound), ClipProperty.y.range.upperBound)
        }
    }

    /// Roving on or off for path points (found at timeline times; nil: every point between the first and last,
    /// which gives one even speed from the first keyframe to the last). Roving points get their times from the
    /// distance along the path; the first and last never rove.
    public mutating func setMotionPathRoving(_ on: Bool, of clipID: UUID, at times: [Time]? = nil) throws {
        try changePath(clipID) { clip, c in
            guard clip.keyframes.motionPath != nil else { throw EditError.outOfRange }
            clip.syncMotionPath()
            let n = clip.keyframes.x.count
            let picked = times.map { c.indices(clip.keyframes.x, at: $0) } ?? Array(0..<n)
            for i in picked where i > 0 && i < n - 1 { clip.keyframes.x[i].spatial?.roving = on }
        }
    }

    /// The motion path of a clip for drawing over the picture; nil when its position doesn't follow one.
    public func motionPath(of clipID: UUID, count: Int = 200) -> MotionPathGraph? {
        guard let at = locate(clipID) else { return nil }
        let clip = tracks[at.track].clips[at.clip]
        let k = clip.keyframes
        guard let g = PathGeometry(k) else { return nil }
        var points: [MotionPathGraph.Point] = []
        for i in k.x.indices {
            let s = k.x[i].spatial ?? SpatialTangents(interpolation: .linear)
            let (tin, tout) = g.tangents[i]
            points.append(.init(time: clip.timelineTime(atSource: k.x[i].time), position: g.points[i],
                                inHandle: g.points[i] + tin, outHandle: g.points[i] + tout,
                                interpolation: s.interpolation, roving: s.roving))
        }
        let segments = g.points.count - 1
        let n = max(2, count)
        var curve: [PathPoint] = []
        for j in 0..<n {
            let u = Double(j) / Double(n - 1) * Double(segments)
            let i = min(Int(u), segments - 1)
            curve.append(g.point(i, u - Double(i)))
        }
        var dots: [PathPoint] = []
        let a = min(points.first!.time, points.last!.time), b = max(points.first!.time, points.last!.time)
        var t = settings.frameRate.ceil(max(a, clip.start))
        while t <= min(b, clip.end), dots.count < 10_000 {
            dots.append(PathPoint(x: clip.value(of: .x, at: t), y: clip.value(of: .y, at: t)))
            t += frame
        }
        let length = (0..<segments).reduce(0.0) { $0 + g.length($1) }
        let constant = k.x.count > 2 && k.x.dropFirst().dropLast().allSatisfy { $0.spatial?.roving == true }
        return MotionPathGraph(points: points, curve: curve, frameDots: dots, length: length, constantSpeed: constant)
    }
}
