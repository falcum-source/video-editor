import EditorCore

/// Each hash opens once. Read the playhead's unit and the rest of the
/// timeline first, wrapping at the out point for replay. Stored as a stack.
struct RenderPrefetch {
    private var pending: [String] = []
    private var position: Time?

    init() {}

    init(_ units: [RenderUnit], playhead: Time, wanted: Set<String>) {
        guard !wanted.isEmpty else { return }
        position = playhead
        var remaining = wanted
        let start = units.firstIndex { $0.range.end > playhead } ?? 0
        for slice in [units[start...], units[..<start]] {
            for unit in slice where remaining.remove(unit.hash) != nil {
                pending.append(unit.hash)
                if remaining.isEmpty { break }
            }
            if remaining.isEmpty { break }
        }
        pending.reverse()
    }

    var isEmpty: Bool { pending.isEmpty }

    /// Only the first refill after a seek or replay changes the order.
    mutating func resume(_ units: [RenderUnit], at playhead: Time) {
        if position != playhead { self = RenderPrefetch(units, playhead: playhead, wanted: Set(pending)) }
    }

    mutating func prioritize(_ hash: String) { pending.append(hash) }

    mutating func next(opening: Int) -> String? {
        guard opening < 4 else { return nil }
        return pending.popLast()
    }
}
