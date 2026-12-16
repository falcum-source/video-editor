import Foundation

/// Music needs the parts that disappear when left and right cancel.
/// Sync and replacement audio still use the ordinary channel average.
enum AnalysisMix: String, CaseIterable, Sendable {
    case average, music
}

/// A bounded stereo fold for finding beats and the ends of the song.
/// Keep the mid signal (L + R) / 2 except where it would lose the side
/// signal (L − R) / 2 to cancellation. Match the 50 ms windows and
/// −45 dB silence floor in MusicRemixer.songRange.
struct MusicAnalysisMix {
    private static let floorPower = pow(10.0, -45 / 10.0)
    private let window: Int
    private var side: [Float] = []
    private var midPower = 0.0
    private var sidePower = 0.0
    private var end = 0

    init(rate: Double) {
        window = max(1, Int(exactly: (rate * 0.05).rounded(.down)) ?? 1)
    }

    mutating func append(_ stereo: [Float], frames: Range<Int>, to mono: inout [Float]) {
        // Timestamp gaps are already in mono. Finish the preceding window
        // at its own position so a dropout stays silent.
        if end != mono.count {
            finish(&mono)
            end = mono.count
        }
        for frame in frames {
            let left = stereo[2 * frame], right = stereo[2 * frame + 1]
            let mid: Float, difference: Float
            if left.isFinite && right.isFinite {
                mid = left * 0.5 + right * 0.5
                difference = left * 0.5 - right * 0.5
            } else {
                mid = left.isFinite ? left : right.isFinite ? right : 0
                difference = 0
            }
            mono.append(mid)
            side.append(difference)
            midPower += Double(mid) * Double(mid)
            sidePower += Double(difference) * Double(difference)
            end += 1
            if side.count == window { finish(&mono) }
        }
    }

    mutating func finish(_ mono: inout [Float]) {
        if midPower < sidePower * Self.floorPower {
            let start = end - side.count
            for i in side.indices { mono[start + i] = side[i] }
        }
        side.removeAll(keepingCapacity: true)
        midPower = 0
        sidePower = 0
    }
}
