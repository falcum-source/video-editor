import EditorCore
import Foundation

/// Only the upper 18 points are owned by the clip label. Preserve a readable
/// start of the name before adding badges, even on tightly packed edits.
struct TimelineClipHeader {
    struct Mark {
        let value: String
        let frame: CGRect
    }

    let title: CGRect
    private(set) var icons: [Mark] = []
    private(set) var badges: [Mark] = []

    init(width: CGFloat, labelled: Bool, disabled: Bool, linked: Bool, nested: Bool,
         grouped: Bool, route: String?, effects: Bool) {
        var left: CGFloat = labelled ? 7 : 4
        var right = width - (width < 64 ? 3 : 4)
        let reserve = min(52, max(18, (right - left) * 0.36))
        if disabled && right - left >= 16 {
            icons.append(Mark(value: "nosign", frame: CGRect(x: left, y: 3, width: 13, height: 12)))
            left += 15
        }
        if let route {
            let span = CGFloat(route.count * 6 + 4)
            if right - left >= reserve + span + 3 {
                badges.append(Mark(value: route, frame: CGRect(x: right - span, y: 3, width: span, height: 13)))
                right -= span + 3
            }
        }
        for (visible, symbol) in [(linked, "link"), (nested, "square.stack.3d.up"), (grouped, "square.on.square")]
            where visible && right - left >= reserve + 16 {
            icons.append(Mark(value: symbol, frame: CGRect(x: left, y: 3, width: 13, height: 12)))
            left += 16
        }
        if effects && right - left >= reserve + 19 {
            badges.append(Mark(value: "FX", frame: CGRect(x: right - 16, y: 3, width: 16, height: 13)))
            right -= 19
        }
        title = CGRect(x: left, y: 2, width: max(0, right - left), height: 16)
    }

    static func route(_ clip: Clip, count: Int) -> String? {
        guard count > 1, clip.audioStreamIndex < count else { return nil }
        return clip.playsAllAudioStreams ? "Mix" : "#\(clip.audioStreamIndex + 1)"
    }
}
