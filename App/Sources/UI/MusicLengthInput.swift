import EditorCore
import Foundation

enum MusicLengthInput {
    /// A pasted value must be one full decimal number. The default number parser
    /// can accept a numeric prefix and silently ignore the rest of a timecode.
    static func target(_ text: String, locale: Locale) -> MusicRemixTarget? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = input.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2,
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) }),
              let seconds = try? Double(input, format: .number.locale(locale).grouping(.never)),
              seconds > 0, seconds <= 86_400 else { return nil }
        return .duration(Time(seconds: seconds))
    }

    static func missingRange(for target: MusicRemixTarget?, rate: FrameRate, locale: Locale) -> String {
        switch target {
        case .videoEnd:
            return "Choose Duration, or extend the video at least two frames past the music start."
        case .endingAt:
            return "Move the playhead at least two frames past the music start, or choose Duration."
        case .marks:
            return "Set In and Out at least two frames apart. The music will start at In."
        case .duration:
            let minimum = rate.time(ofFrame: 2).seconds.formatted(.number.locale(locale).precision(.fractionLength(0...3)))
            return "Enter at least two frames of music (about \(minimum) s)."
        case nil:
            let maximum = 86_400.formatted(.number.locale(locale).grouping(.never))
            return "Enter a number of seconds above zero and up to \(maximum)."
        }
    }
}
