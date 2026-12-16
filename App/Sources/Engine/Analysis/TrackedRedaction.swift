import EditorCore

extension Mask {
    /// Vision writes the tracked centre in source coordinates. A word can
    /// be just one picture long, so even a single position key counts.
    var hasTrackedRedaction: Bool {
        mode != .cut && (!centerX.keyframes.isEmpty || !centerY.keyframes.isEmpty)
    }
}

extension Clip {
    /// These effects can copy a face or move it away from its measured box.
    /// Crop just changes alpha. Clip transforms and transitions come later
    /// and already move the obscured picture.
    var movesTrackedRedaction: Bool {
        guard masks.contains(where: \.hasTrackedRedaction) else { return false }
        return effects.contains { effect in
            guard effect.enabled else { return false }
            switch effect.kind {
            case .mirror, .kaleidoscope, .cameraShake, .zoomPunch, .glitch, .lensDistortion,
                 .rgbSplit, .vhs, .radialBlur, .motionBlur:
                return true
            default: return false
            }
        }
    }

    /// A tracked box describes the sampled picture. The following frame
    /// may contain a second, completely uncovered mouth in a different spot.
    func allowsInterpolation(at time: Time) -> Bool {
        guard !masks.isEmpty else { return true }
        let source = sourceTime(at: time)
        return !masks.contains { $0.hasTrackedRedaction && $0.needsRedaction(at: source) }
    }
}
