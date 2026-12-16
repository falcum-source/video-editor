import EditorCore

/// Decide whether the decoder must supply a second picture for optical
/// flow. No frame cache: the composition asks again after any stack edit.
enum MotionBlurSampling {
    static func needsPrevious(_ effects: [Effect]) -> Bool {
        // Same owner as flowQuality and shutterAngle, including duplicates.
        guard let blur = effects.first(where: { $0.enabled && $0.kind == .motionBlur }) else { return false }
        if constant(blur.parameters["shutterAngle"]) == 0 { return false }
        guard let quality = blur.parameters["quality"] else { return true }
        if let fixed = constant(quality), fixed.isFinite { return fixed.rounded() >= 2 }
        return quality.value.rounded() >= 2 || quality.keyframes.contains { $0.value.rounded() >= 2 }
    }

    /// When there are keys the base value is never sampled. Equal endpoints
    /// can still swing through a different value with temporal handles.
    private static func constant(_ setting: Animatable?) -> Double? {
        guard let setting else { return nil }
        guard let first = setting.keyframes.first else { return setting.value }
        return setting.keyframes.allSatisfy { $0.temporal == nil && $0.value == first.value }
            ? first.value : nil
    }
}
