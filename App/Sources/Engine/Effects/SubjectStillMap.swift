import EditorCore
import Foundation

/// A Vision label is meaningful only in its own observation. Keep the
/// upright, top-left map for this review, never in the project or cache.
struct SubjectStillMap: Sendable {
    struct Choice: Identifiable, Sendable {
        let id: Int
        let x, y: Double
    }

    let choices: [Choice]
    private let width, height: Int
    private let bytes: [UInt8]

    init?(_ data: UnsafeBufferPointer<UInt8>, width: Int, height: Int, stride: Int, instances: IndexSet) {
        guard (1...2048).contains(width), (1...2048).contains(height), stride >= width,
              height <= data.count / stride else { return nil }
        var labels = [UInt8]()
        labels.reserveCapacity(width * height)
        var count = [Int](repeating: 0, count: 256)
        var sx = count, sy = count
        for y in 0..<height {
            for x in 0..<width {
                let raw = data[y * stride + x]
                labels.append(raw)
                if raw != 0 {
                    let i = Int(raw)
                    count[i] += 1
                    sx[i] += x
                    sy[i] += y
                }
            }
        }
        var found: [Choice] = []
        for id in 1...255 where count[id] > 0 && instances.contains(id) {
            let x = (Double(sx[id]) / Double(count[id]) + 0.5) / Double(width)
            let y = (Double(sy[id]) / Double(count[id]) + 0.5) / Double(height)
            found.append(Choice(id: id, x: x, y: y))
        }
        guard !found.isEmpty else { return nil }
        choices = found.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        self.width = width
        self.height = height
        bytes = labels
    }

    func label(x: Double, y: Double) -> Int? {
        guard x >= 0, y >= 0, x < 1, y < 1 else { return nil }
        let id = Int(bytes[Int(y * Double(height)) * width + Int(x * Double(width))])
        return choices.contains { $0.id == id } ? id : nil
    }
}

enum SubjectStillPolicy {
    static let side = 4096
    static func fits(width: Int, height: Int) -> Bool {
        (1...side).contains(width) && (1...side).contains(height) && width * height <= 9_000_000
    }

    static func restriction(_ clip: Clip, item: MediaItem, at time: Time) -> String? {
        guard (item.kind == .video || item.kind == .image), item.animation?.isAnimated != true,
              !item.isHDR else { return "Use an SDR video or a still photo." }
        guard fits(width: item.width, height: item.height) else {
            return "Use a picture up to 9 MP and 4096 pixels per side."
        }
        guard clip.masks.isEmpty, clip.stabilization == nil, !clip.effects.contains(where: \.enabled) else {
            return "Choose a clip without masks, stabilization or active effects."
        }
        guard clip.range.contains(time) else { return "Move the playhead inside the clip." }
        return nil
    }
}
