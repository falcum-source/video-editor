/// Video cuts need to represent *both* the input timestamps and their
/// positions on the edit grid. A 60 kHz trim on a 90 kHz capture, for
/// instance, needs 180 kHz. Prefer the original clock if no exact fit.
enum PictureClock {
    static func combining(_ source: Int32, with other: Int32) -> Int32 {
        guard source > 0, other > 0 else { return source }
        var a = source
        var b = other
        while b > 0 { (a, b) = (b, a % b) }
        return Int32(exactly: Int64(source / a) * Int64(other)) ?? source
    }
}
