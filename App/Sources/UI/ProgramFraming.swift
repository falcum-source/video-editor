import Foundation

/// A point in the picture survives a dock resize or a change of display.
/// A percentage means display pixels per sequence pixel, independent of
/// the resolution the playback engine can currently sustain.
struct ProgramPosition: Equatable {
    static let steps: [CGFloat] = [0.25, 0.5, 0.75, 1, 1.5, 2, 4]
    static let centre = CGPoint(x: 0.5, y: 0.5)
    static let fit = ProgramPosition()

    let zoom: CGFloat?
    let focus: CGPoint

    init(zoom: CGFloat? = nil, focus: CGPoint = Self.centre) {
        guard let zoom, zoom.isFinite, zoom > 0 else {
            self.zoom = nil
            self.focus = Self.centre
            return
        }
        self.zoom = max(0.1, min(8, zoom))
        self.focus = CGPoint(x: focus.x.isFinite ? min(1, max(0, focus.x)) : 0.5,
                             y: focus.y.isFinite ? min(1, max(0, focus.y)) : 0.5)
    }

    var title: String {
        guard let zoom else { return "Fit" }
        return "\(Int((zoom * 100).rounded()))%"
    }
}

struct ProgramFraming: Equatable {
    let room: CGSize
    let fit: CGSize
    let picture: CGRect
    let zoom: CGFloat
    let fitZoom: CGFloat
    let scale: CGFloat
    var canPan: Bool { picture.width > room.width || picture.height > room.height }
    var offset: CGSize {
        CGSize(width: picture.midX - room.width / 2, height: picture.midY - room.height / 2)
    }

    init(room: CGSize, pixels: CGSize, displayScale: CGFloat, position: ProgramPosition) {
        guard [room.width, room.height, pixels.width, pixels.height, displayScale].allSatisfy({
            $0.isFinite && $0 >= 0.001 && $0 < 1_000_000
        }) else {
            self.room = .zero
            fit = .zero
            picture = .zero
            fitZoom = 1
            zoom = 1
            scale = 1
            return
        }
        self.room = room
        let ratio = min(room.width / pixels.width, room.height / pixels.height)
        fit = CGSize(width: pixels.width * ratio, height: pixels.height * ratio)
        fitZoom = ratio * displayScale
        zoom = position.zoom ?? fitZoom
        scale = zoom / fitZoom
        let width = fit.width * scale
        let height = fit.height * scale
        // Never pan into empty space, including on the shorter letterboxed axis.
        func origin(_ length: CGFloat, in room: CGFloat, at focus: CGFloat) -> CGFloat {
            guard length > room else { return (room - length) / 2 }
            return min(0, max(room - length, room / 2 - length * focus))
        }
        picture = CGRect(x: origin(width, in: room.width, at: position.focus.x),
                         y: origin(height, in: room.height, at: position.focus.y),
                         width: width, height: height)
    }

    /// Apply a complete gesture against its starting rectangle. This avoids
    /// cumulative drift and tracks the point between two moving fingertips.
    func moved(from start: CGPoint, to end: CGPoint, magnification: CGFloat = 1) -> ProgramPosition {
        guard !picture.isEmpty else { return .fit }
        let factor = magnification.isFinite && magnification > 0 ? magnification : 1
        let next = min(8, max(0.1, zoom * factor))
        func focus(_ first: CGFloat, _ last: CGFloat, _ origin: CGFloat,
                   _ length: CGFloat, _ room: CGFloat) -> CGFloat {
            let scaled = length * next / zoom
            guard scaled > room else { return 0.5 }
            let margin = room / 2 / scaled
            let point = (first - origin) / length + (room / 2 - last) / scaled
            return max(margin, min(1 - margin, point))
        }
        return ProgramPosition(zoom: next, focus: CGPoint(
            x: focus(start.x, end.x, picture.minX, picture.width, room.width),
            y: focus(start.y, end.y, picture.minY, picture.height, room.height)))
    }
}
