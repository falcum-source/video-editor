import EditorCore
import Foundation

/// Inspection changes a paused frame's detail once, never on each pan or
/// magnification change. Marks, targets and the playhead are independent.
struct SourceStillRequest: Equatable {
    let media: UUID
    let asset: ObjectIdentifier?
    let time: EditorCore.Time
    let longSide: CGFloat
    let limited: Bool

    init(media: UUID, asset: ObjectIdentifier?, time: EditorCore.Time,
         pixels: CGSize?, inspecting: Bool, limited: Bool) {
        self.media = media
        self.asset = asset
        self.time = time
        self.limited = limited
        if let pixels, inspecting, !limited {
            longSide = min(2048, max(640, max(pixels.width, pixels.height)))
        } else {
            longSide = 640
        }
    }

    func sameFrame(as other: Self) -> Bool {
        media == other.media && asset == other.asset && time == other.time
    }
}
