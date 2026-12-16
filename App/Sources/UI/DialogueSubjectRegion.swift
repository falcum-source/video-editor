import EditorCore
import Foundation

/// Coordinates always refer to the upright source image, never the black bars around it.
struct DialogueSubjectRegion {
    private(set) var box = PictureBox(centerX: 0, centerY: 0, width: 0.16, height: 0.28)
    private(set) var selected = false

    mutating func change(_ key: WritableKeyPath<PictureBox, Double>, to value: Double) {
        box[keyPath: key] = value
        constrain()
    }

    mutating func drag(from start: CGPoint, to end: CGPoint, size: CGSize, initial: DialogueSubjectRegion) {
        guard size.width > 0, size.height > 0 else { return }
        let x = Double(start.x / size.width) - 0.5, y = Double(start.y / size.height) - 0.5
        let dx = Double((end.x - start.x) / size.width), dy = Double((end.y - start.y) / size.height)
        box = initial.box
        if initial.selected, abs(x - box.centerX) <= box.width / 2, abs(y - box.centerY) <= box.height / 2 {
            box.centerX += dx
            box.centerY += dy
        } else if abs(end.x - start.x) >= 6 || abs(end.y - start.y) >= 6 {
            let right = min(0.5, max(-0.5, x + dx)), bottom = min(0.5, max(-0.5, y + dy))
            box.centerX = (x + right) / 2
            box.centerY = (y + bottom) / 2
            box.width = abs(right - x)
            box.height = abs(bottom - y)
        } else {
            box.centerX = x
            box.centerY = y
        }
        constrain()
    }

    private mutating func constrain() {
        box.width = min(1, max(0.04, box.width))
        box.height = min(1, max(0.04, box.height))
        let x = (1 - box.width) / 2, y = (1 - box.height) / 2
        box.centerX = min(x, max(-x, box.centerX))
        box.centerY = min(y, max(-y, box.centerY))
        selected = true
    }
}
