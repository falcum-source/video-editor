import Foundation

/// Which way a transition moves the pictures.
public enum TransitionDirection: String, Codable, CaseIterable, Sendable {
    case left, right, up, down

    /// One step in that direction, x right and y down.
    public var vector: (x: Double, y: Double) {
        switch self {
        case .left: return (-1, 0)
        case .right: return (1, 0)
        case .up: return (0, -1)
        case .down: return (0, 1)
        }
    }
}

// The gaming and short-form transitions' names, curves and how older versions see them. The app draws them
// (App/Sources/Engine/Effects/TransitionRenderer.swift).
extension TransitionKind {
    /// The kinds every version has had (the Windows app and older iPad versions know only these).
    public static let older: [TransitionKind] = [.crossDissolve, .dipToBlack, .dipToWhite, .wipeLeft, .wipeRight]

    /// The kind a version without this one shows instead (saved as `kind`, see `Transition`).
    public var olderKind: TransitionKind {
        switch self {
        case .crossDissolve, .dipToBlack, .dipToWhite, .wipeLeft, .wipeRight: return self
        case .flash, .lightLeak: return .dipToWhite
        case .slideLeft, .pushLeft, .whipPanLeft: return .wipeLeft
        case .slideRight, .pushRight, .whipPanRight: return .wipeRight
        default: return .crossDissolve
        }
    }

    /// The direction the pictures move in, for whip pans, slides and pushes.
    public var direction: TransitionDirection? {
        switch self {
        case .whipPanLeft, .slideLeft, .pushLeft: return .left
        case .whipPanRight, .slideRight, .pushRight: return .right
        case .whipPanUp, .slideUp, .pushUp: return .up
        case .whipPanDown, .slideDown, .pushDown: return .down
        default: return nil
        }
    }

    /// The curve a new transition of this kind gets (and one saved without its own). The older kinds keep linear.
    public var defaultEasing: Easing {
        switch self {
        case .crossDissolve, .dipToBlack, .dipToWhite, .wipeLeft, .wipeRight, .lumaFade, .glitch: return .linear
        case .slideLeft, .slideRight, .slideUp, .slideDown, .pushLeft, .pushRight, .pushUp, .pushDown: return .easeOut
        default: return .easeInOut
        }
    }

    /// A good length for a new one: quick moves are short.
    public var suggestedDuration: Time {
        switch self {
        case .whipPanLeft, .whipPanRight, .whipPanUp, .whipPanDown, .glitch, .flash: return Time(seconds: 0.4)
        case .zoomIn, .zoomOut, .spin, .slideLeft, .slideRight, .slideUp, .slideDown,
             .pushLeft, .pushRight, .pushUp, .pushDown: return Time(seconds: 0.5)
        case .lightLeak: return Time(seconds: 1.2)
        default: return Time(seconds: 1)
        }
    }

    var gamingTitle: String? {
        switch self {
        case .zoomIn: return "Zoom in"
        case .zoomOut: return "Zoom out"
        case .spin: return "Spin"
        case .glitch: return "Glitch"
        case .flash: return "Flash"
        case .lightLeak: return "Light leak"
        case .lumaFade: return "Luma fade"
        case .whipPanLeft: return "Whip pan left"
        case .whipPanRight: return "Whip pan right"
        case .whipPanUp: return "Whip pan up"
        case .whipPanDown: return "Whip pan down"
        case .slideLeft: return "Slide left"
        case .slideRight: return "Slide right"
        case .slideUp: return "Slide up"
        case .slideDown: return "Slide down"
        case .pushLeft: return "Push left"
        case .pushRight: return "Push right"
        case .pushUp: return "Push up"
        case .pushDown: return "Push down"
        default: return nil
        }
    }

    /// A share of the way 0…1 through a curve, kept inside 0…1 (a curve that overshoots stops at the ends).
    public static func ease(_ x: Double, _ easing: Easing) -> Double {
        let x = min(max(x, 0), 1)
        // Hold would freeze a transition until its very end: played as a cut in the middle instead.
        if easing == .hold { return x < 0.5 ? 0 : 1 }
        let y = easing.progress(x)
        return y.isFinite ? min(max(y, 0), 1) : x
    }
}
