import Foundation

enum InspectorSizing {
    /// Each pane scrolls vertically. A narrow split keeps the whole width
    /// for the active pane while a keyboard leaves too little room for both.
    struct Split {
        enum Layout { case columns, rows, activeOnly }
        let layout: Layout
        let headings: Bool

        init(size: CGSize, headingHeight: CGFloat, editing: Bool) {
            let stacked = size.width < 402
            let height = stacked ? (size.height - 1) / 2 : size.height
            let needed: CGFloat = editing ? 88 : 44
            layout = !stacked ? .columns : height < needed ? .activeOnly : .rows
            headings = height >= needed + headingHeight
        }
    }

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

extension InspectorSizing {
    static func inlineParameters(width: CGFloat, largeText: Bool) -> Bool {
        !largeText && width >= 608
    }

    /// Title and value, input, keyframe navigation and reset, in that order.
    /// Reserve the Curve menu even before the first key, so adding a key
    /// doesn't shift the slider thumb or navigation buttons under a finger.
    static func parameterFrames(width: CGFloat, largeText: Bool, height: (Int, CGFloat) -> CGFloat) -> [CGRect] {
        let target: CGFloat = 44
        let keys: CGFloat = 3 * target + 80
        let wide = inlineParameters(width: width, largeText: largeText)
        let sideBySide = width >= 2 * target
        let title = wide ? min(256, max(184, width * 0.25)) : (sideBySide ? width - target : width)
        let widths = [title, wide ? width - title - keys - target : width, wide ? keys : width, target]
        let sizes = widths.enumerated().map { index, column in
            CGSize(width: column, height: max(target, height(index, column)))
        }
        if wide {
            let middle = (sizes.map(\.height).max() ?? target) / 2
            var x: CGFloat = 0
            return sizes.map { size in
                defer { x += size.width }
                return CGRect(x: x, y: middle - size.height / 2, width: size.width, height: size.height)
            }
        }
        let top = sideBySide ? max(sizes[0].height, sizes[3].height) : sizes[0].height + sizes[3].height
        return [
            CGRect(origin: .zero, size: sizes[0]),
            CGRect(origin: CGPoint(x: 0, y: top), size: sizes[1]),
            CGRect(origin: CGPoint(x: 0, y: top + sizes[1].height), size: sizes[2]),
            CGRect(origin: CGPoint(x: width - target, y: sideBySide ? 0 : sizes[0].height), size: sizes[3])
        ]
    }
}
