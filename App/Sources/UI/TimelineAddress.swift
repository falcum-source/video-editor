import EditorCore
import Foundation

/// Resolve user input in the active sequence's timebase. The clock is always
/// zero-based non-drop. Only an explicit final semicolon requests drop-frame.
struct TimelineAddress {
    enum Unit: String, CaseIterable {
        case timecode = "Timecode", frames = "Frames", seconds = "Seconds"
    }

    enum Issue: String, Error {
        case number = "Enter seconds, a timecode or a frame number ending in f."
        case frames = "Enter a whole frame number or a signed frame offset."
        case format = "Enter HH:MM:SS:FF or timecode digits."
        case range = "Outside this sequence."
        case unsupported = "Drop-frame needs 29.97 or 59.94 fps."
        case skipped = "This frame number is skipped in drop-frame timecode."
    }

    let rate: FrameRate
    let duration: Time
    let origin: Time
    private var nominal: Int64 { max(1, Int64(rate.framesPerSecond.rounded())) }
    var frameDigits: Int { nominal > 100 ? 3 : 2 }

    func read(_ input: String, unit: Unit) -> Result<Time, Issue> {
        guard input.utf8.count <= 96 else { return .failure(.range) }
        // A localized number pad can produce decimal digits outside ASCII.
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).map { c -> String in
            if c == "−" { return "-" }
            if c.isNumber, let n = c.wholeNumberValue, (0...9).contains(n),
               c.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) { return String(n) }
            return String(c)
        }.joined()
        if unit == .timecode || text.contains(":") || text.contains(";") {
            return code(text)
        }
        if unit == .frames || text.last == "f" || text.last == "F" {
            let digits = text.last == "f" || text.last == "F" ? String(text.dropLast()) : text
            guard let index = Int64(digits) else { return .failure(.frames) }
            let base = digits.first == "+" || digits.first == "-" ? rate.frameIndex(at: origin) : 0
            let (target, overflow) = base.addingReportingOverflow(index)
            return overflow ? .failure(.range) : position(target)
        }
        let seconds = text.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "٫", with: ".")
        guard let n = Double(seconds), n.isFinite else { return .failure(.number) }
        guard n >= 0, n <= duration.seconds, n * Double(Time.perSecond) < Double(Int64.max) else {
            return .failure(.range)
        }
        let (whole, remainder) = Time(seconds: n).flicks.quotientAndRemainder(dividingBy: rate.frame.flicks)
        return position(whole + (remainder * 2 >= rate.frame.flicks ? 1 : 0))
    }

    func position(_ index: Int64) -> Result<Time, Issue> {
        guard index >= 0, index <= duration.flicks / rate.frame.flicks else { return .failure(.range) }
        return .success(rate.time(ofFrame: index))
    }

    private func code(_ text: String) -> Result<Time, Issue> {
        let drop = text.contains(";")
        var fields: [Substring]
        if text.contains(":") || drop {
            fields = text.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == ";" }
            guard fields.count == 4, !drop || (text.filter { $0 == ";" }.count == 1 &&
                text.hasSuffix(";" + fields[3])) else { return .failure(.format) }
        } else {
            guard !text.isEmpty, text.count <= 11 + frameDigits else { return .failure(.format) }
            let padded = String(repeating: "0", count: max(0, 6 + frameDigits - text.count)) + text
            let hms = padded.dropLast(frameDigits)
            fields = [hms.dropLast(4), hms.dropLast(2).suffix(2), hms.suffix(2), padded.suffix(frameDigits)]
        }
        // Bound each field before multiplication. Time fits at most seven hour digits.
        guard nominal <= 1_000, fields[0].count <= 7, fields[1].count <= 2, fields[2].count <= 2,
              fields[3].count <= frameDigits,
              fields.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let h = Int64(fields[0]), let m = Int64(fields[1]), m < 60,
              let s = Int64(fields[2]), s < 60, let f = Int64(fields[3]), f < nominal else {
            return .failure(.format)
        }
        let minutes = h * 60 + m
        var index = (minutes * 60 + s) * nominal + f
        if drop {
            guard rate == .ntsc30 || rate == .ntsc60 else { return .failure(.unsupported) }
            let skip = nominal / 15
            guard minutes % 10 == 0 || s != 0 || f >= skip else { return .failure(.skipped) }
            index -= (minutes - minutes / 10) * skip
        }
        return position(index)
    }
}
