import EditorCore

extension ColorAdjustment {
    /// A basic preset replaces the five primary controls and their animation only.
    func replacingBasic(with preset: ColorAdjustment) -> ColorAdjustment {
        var result = preset
        result.grade = grade
        result.lut = lut
        result.keyframes = keyframes.filter { $0.key.gradeSection != nil }
        return result
    }
}
