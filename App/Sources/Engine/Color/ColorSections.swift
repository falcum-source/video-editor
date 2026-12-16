import EditorCore

extension ColorParameter {
    /// Basic correction sits outside the switchable grade.
    var gradeSection: GradeSection? {
        switch self {
        case .exposure, .contrast, .saturation, .temperature, .tint: nil
        case .highlights, .shadows, .whites, .blacks: .tone
        case .vibrance, .fadedFilm, .sharpen: .creative
        case .vignetteAmount, .vignetteMidpoint, .vignetteRoundness, .vignetteFeather: .vignette
        }
    }
}

extension ColorAdjustment {
    /// Use the same defaults as bypass. Resetting one section preserves the
    /// switch positions, the other sections' animation and the separate LUT.
    mutating func clearGrade(_ section: GradeSection? = nil) {
        if let section {
            let switches = grade.off
            grade.off = [section]
            grade = grade.active
            grade.off = switches
            keyframes = keyframes.filter { $0.key.gradeSection != section }
        } else {
            grade = .identity
            keyframes = keyframes.filter { $0.key.gradeSection == nil }
        }
    }
}
