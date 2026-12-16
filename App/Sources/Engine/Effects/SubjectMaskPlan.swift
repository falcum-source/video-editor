import EditorCore
import Foundation

/// The source image alone determines the raw Vision mask. Feather, colour
/// and blur can still animate independently on the effect's source clock.
struct SubjectMaskPlan {
    let background: Int
    let blur: CGFloat
    let anySubject: Bool
    let pictureTime: Time

    init?(_ effect: Effect, at time: Time, scale: CGFloat, unchangedPhoto: Bool) {
        background = Int(effect.value("background", at: time).rounded())
        blur = background == 1 ? CGFloat(effect.value("blur", at: time)) * scale : 0
        // The foreground and background would be the very same image.
        if background == 1, blur < 0.3 { return nil }
        anySubject = effect.value("subject", at: time) >= 0.5
        pictureTime = unchangedPhoto ? .zero : time
    }
}
