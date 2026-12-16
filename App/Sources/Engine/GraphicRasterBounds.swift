import EditorCore
import Foundation

/// Drawing coverage in editor coordinates (y down), before intersecting with the frame.
enum GraphicRasterBounds {
    static func rect(_ shape: GraphicShape, _ state: ShapeState, frameHeight: CGFloat) -> CGRect {
        let angle = state.rotation * .pi / 180
        let c = abs(cos(angle)), s = abs(sin(angle))
        // Lines and arrows have zero height in ShapeState, even when the head spreads vertically.
        var height = state.height
        if shape.kind == .arrow {
            let points = shape.outline(width: state.width, height: 0)
            height = points.reduce(0.0) { max($0, 2 * abs($1.y)) }
        }
        // Rotate the full box. A reveal clips the paint, never the gradient or path geometry.
        // Keep room for round caps, antialiasing and shadows in frame coordinates.
        var margin = state.strokeWidth + 2
        if let shadow = shape.shadow {
            margin += (shadow.radius * 3 + max(abs(shadow.offsetX), abs(shadow.offsetY))) * Double(frameHeight)
        }
        let x = (state.width * c + height * s) / 2 + margin
        let y = (state.width * s + height * c) / 2 + margin
        return CGRect(x: state.centerX - x, y: state.centerY - y, width: 2 * x, height: 2 * y)
    }
}
