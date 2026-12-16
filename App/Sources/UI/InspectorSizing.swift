import Foundation

enum InspectorSizing {
    /// Keep three complete action targets across the main inspector at
    /// the smallest Studio Wide sizes. Nested groups can be narrower.
    static func inset(width: CGFloat) -> CGFloat {
        min(8, max(0, (width - 132) / 2))
    }

    /// Previous, diamond and next keep their reading order and full hit
    /// areas. Group the arrows below the diamond when the row won't fit.
    static func navigation(width: CGFloat) -> [CGRect] {
        let target: CGFloat = 44
        func button(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(x: x, y: y, width: target, height: target)
        }
        if width >= 3 * target {
            return [button(0, 0), button(target, 0), button(2 * target, 0)]
        }
        if width >= 2 * target {
            return [button(0, target), button(target / 2, 0), button(target, target)]
        }
        return [button(0, 0), button(0, target), button(0, 2 * target)]
    }
}
