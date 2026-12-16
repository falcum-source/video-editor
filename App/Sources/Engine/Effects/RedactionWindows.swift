import EditorCore

/// An immutable lookup shared by all the render segments of one clip.
/// Only the exact non-overlapping visibility keys emitted for tracked
/// words qualify. Unrecognized edits keep the ordinary ordered stack.
final class RedactionWindows: Sendable {
    static let minimum = 8
    private struct Window {
        let start: Time
        let end: Time
        let index: Int
    }

    private let source: [Mask]
    private let windows: [Window]

    init(_ masks: [Mask]) {
        source = masks
        windows = Self.prepare(masks)
    }

    private static func prepare(_ masks: [Mask]) -> [Window] {
        guard masks.count >= minimum else { return [] }
        var windows = [Window]()
        windows.reserveCapacity(masks.count)
        for (index, mask) in masks.enumerated() {
            let keys = mask.opacity.keyframes
            guard mask.hasTrackedRedaction, !mask.inverted,
                  keys.count == 2 || keys.count == 3,
                  keys.allSatisfy({ $0.easing == .hold && $0.temporal == nil }),
                  keys[0].time == .zero else { return [] }
            let on = keys[keys.count - 2], off = keys[keys.count - 1]
            guard on.value == 1, off.value == 0, on.time < off.time else { return [] }
            if keys.count == 3, keys[0].value != 0 || on.time <= .zero { return [] }
            // Before its first key, Core uses that key's value.
            let start = keys.count == 2 ? Time(flicks: .min) : on.time
            windows.append(Window(start: start, end: off.time, index: index))
        }
        windows.sort { $0.start < $1.start }
        for i in 1..<windows.count where windows[i].start < windows[i - 1].end { return [] }
        return windows
    }

    /// Compare the actual mask stack, since a clip UUID can survive an
    /// edit. The normal path shares immutable copy-on-write storage.
    func candidates(in masks: [Mask], at time: Time) -> [Mask] {
        guard !windows.isEmpty, source == masks else { return masks }
        var low = 0, high = windows.count
        while low < high {
            let mid = (low + high) / 2
            if windows[mid].end <= time { low = mid + 1 } else { high = mid }
        }
        guard low < windows.count, windows[low].start <= time else { return [] }
        return [masks[windows[low].index]]
    }
}
