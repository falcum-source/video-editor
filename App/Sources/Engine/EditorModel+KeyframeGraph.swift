import EditorCore
import Foundation

// The keyframe graph for the screens (Core: KeyframeGraph.swift, KeyframeGraphEdits.swift; docs/effects-and-keyframes.md,
// "Keyframe graph"). Reading needs no undo step; each edit is one ("Keyframe interpolation", "Move keyframes",
// "Keyframe handle", "Paste keyframes", "Motion path"), none when nothing changed, and false when it can't be done
// (a locked track, something gone, a keyframe that would pass another). Times are timeline times. For a drag, call
// `beginDrag()` first and `endDrag(name)` after: every change in between is one undo step.
extension EditorModel {
    /// The value and speed graphs of a keyframed number over a timeline range, with its keyframes and handles.
    func keyframeGraph(_ property: KeyframedProperty, of clipID: UUID, range: TimeRange, count: Int = 200) -> KeyframeGraph? {
        try? project.graphSamples(property: property, clip: clipID, range: range, count: count)
    }

    /// Bound the dragged key so reversing direction responds immediately. Handles can extend further.
    func keyframeValueLimits(_ property: KeyframedProperty, of clipID: UUID) -> ClosedRange<Double>? {
        switch property {
        case .clip(let p): return p.range
        case .mask(_, let p): return p.range
        case .shape(_, let p): return p.range
        case .color(let p): return p.range
        case .lutIntensity: return 0...1
        case .effect(let id, let p):
            return project.clip(clipID)?.effects.first { $0.id == id }?.kind.parameter(p)?.range
        case .audioEffect(let id, let p):
            return project.clip(clipID)?.audioEffects.first { $0.id == id }?.kind.parameter(p)?.range
        }
    }

    /// Every keyframe of a keyframed number (select all).
    func allKeyframeTimes(_ property: KeyframedProperty, of clipID: UUID) -> [Time] {
        (try? project.keyframeTimes(property, of: clipID)) ?? []
    }

    @discardableResult
    func setKeyframeInterpolation(_ kind: KeyframeInterpolation, _ property: KeyframedProperty, of clipID: UUID,
                                  at times: [Time]) -> Bool {
        edit("Keyframe interpolation") { try $0.setKeyframeInterpolation(kind, property, of: clipID, at: times) }
    }

    /// Moves keyframes by a time and a value change. Returns their new times (nil when refused), for the selection.
    @discardableResult
    func moveKeyframes(_ property: KeyframedProperty, of clipID: UUID, at times: [Time], by offset: Time,
                       valueBy delta: Double = 0) -> [Time]? {
        var moved: [Time] = []
        guard edit("Move keyframes", { moved = try $0.moveKeyframes(property, of: clipID, at: times, by: offset, valueBy: delta) })
        else { return nil }
        return moved
    }

    /// Drags a handle to a point of the value graph (timeline time, value).
    @discardableResult
    func setKeyframeHandle(_ property: KeyframedProperty, of clipID: UUID, at time: Time, side: KeyframeHandleSide,
                           toTime handleTime: Time, value: Double, breakHandles: Bool = false) -> Bool {
        edit("Keyframe handle") {
            try $0.setKeyframeHandle(property, of: clipID, at: time, side: side, toTime: handleTime, value: value,
                                     breakHandles: breakHandles)
        }
    }

    /// Sets a handle by numbers: speed per timeline second, influence 0…1.
    @discardableResult
    func setKeyframeHandle(_ property: KeyframedProperty, of clipID: UUID, at time: Time, side: KeyframeHandleSide,
                           speed: Double, influence: Double, breakHandles: Bool = false) -> Bool {
        edit("Keyframe handle") {
            try $0.setKeyframeHandle(property, of: clipID, at: time, side: side, speed: speed, influence: influence,
                                     breakHandles: breakHandles)
        }
    }

    /// Copies keyframes for `pasteKeyframes` (kept in memory; false when there were none there).
    @discardableResult
    func copyKeyframes(_ property: KeyframedProperty, of clipID: UUID, at times: [Time]) -> Bool {
        guard let board = try? project.copyKeyframes(property, of: clipID, at: times), !board.isEmpty else { return false }
        KeyframeClipboardMemory.shared.board = board
        return true
    }

    var canPasteKeyframes: Bool { KeyframeClipboardMemory.shared.board != nil }

    /// Pastes the copied keyframes with the first at a timeline time. Returns their times (nil when refused).
    @discardableResult
    func pasteKeyframes(into property: KeyframedProperty, of clipID: UUID, at time: Time) -> [Time]? {
        guard let board = KeyframeClipboardMemory.shared.board else { return nil }
        var pasted: [Time] = []
        guard edit("Paste keyframes", { pasted = try $0.pasteKeyframes(board, into: property, of: clipID, at: time) })
        else { return nil }
        return pasted
    }

    // MARK: Motion path

    /// The clip's motion path for drawing over the preview; nil when its position doesn't follow one.
    func motionPath(of clipID: UUID) -> MotionPathGraph? { project.motionPath(of: clipID) }

    @discardableResult
    func setMotionPath(_ on: Bool, of clipID: UUID) -> Bool {
        edit("Motion path") { try $0.setMotionPath(on, of: clipID) }
    }

    @discardableResult
    func setSpatialInterpolation(_ kind: SpatialInterpolation, of clipID: UUID, at times: [Time]) -> Bool {
        edit("Motion path") { try $0.setSpatialInterpolation(kind, of: clipID, at: times) }
    }

    @discardableResult
    func setMotionPathTangent(of clipID: UUID, at time: Time, side: KeyframeHandleSide, to handle: PathPoint,
                              breakTangents: Bool = false) -> Bool {
        edit("Motion path") {
            try $0.setMotionPathTangent(of: clipID, at: time, side: side, to: handle, breakTangents: breakTangents)
        }
    }

    @discardableResult
    func moveMotionPathPoint(of clipID: UUID, at time: Time, to point: PathPoint) -> Bool {
        edit("Motion path") { try $0.moveMotionPathPoint(of: clipID, at: time, to: point) }
    }

    /// Roving for some points, or (`times` nil) one even speed from the first keyframe to the last.
    @discardableResult
    func setMotionPathRoving(_ on: Bool, of clipID: UUID, at times: [Time]? = nil) -> Bool {
        edit("Motion path") { try $0.setMotionPathRoving(on, of: clipID, at: times) }
    }
}

/// The keyframes copied in a graph, for the app's lifetime (a keyframe copy doesn't go on the system clipboard).
final class KeyframeClipboardMemory: @unchecked Sendable {
    static let shared = KeyframeClipboardMemory()
    private let lock = NSLock()
    private var stored: KeyframeClipboard?

    var board: KeyframeClipboard? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
