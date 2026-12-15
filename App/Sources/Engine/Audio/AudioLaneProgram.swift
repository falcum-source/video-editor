import Foundation
import EditorCore

/// What one audio lane of the composition plays, for its effects tap: where each clip with audio effects sounds on
/// the lane and the effects it has. Made with the composition and never changed, so the audio thread can read it
/// without locks.
struct AudioLaneProgram: Sendable {
    struct Piece: Sendable {
        /// Where the clip sounds on the lane: the clip plus what it plays past its edges during transitions.
        let range: TimeRange
        /// The clip, for its timing (speed, ramp, reverse: `Clip.sourceTime(at:)`).
        let clip: Clip
        /// The clip's switched-on audio effects, in order.
        let effects: [AudioEffect]
        /// Gain past what the mix's volume ramps can give (they stop at 1): the clip's loudest point over 1, times
        /// its track's fader and the master (`CompositionBuilder`). 1 for none.
        var boost: Float = 1

        /// The clip's source time at a timeline time (keyframes are in source time).
        func sourceTime(at time: Time) -> Time { clip.sourceTime(at: time) }
    }

    /// In time order, never overlapping.
    private(set) var pieces: [Piece] = []
    /// The lane's track's pan (Mixer.swift), applied to the first two channels.
    var pan: Double = 0
    /// Where the lane's levels go for the meters (`AudioMeterBus`), during playback.
    var meters: AudioMeterBus? = nil
    var meterSlot: Int? = nil

    var isEmpty: Bool { pieces.isEmpty }
    /// Whether the lane needs an effects tap at all: effects, gain over 1, pan or meters.
    var needsTap: Bool { !pieces.isEmpty || pan != 0 || (meters != nil && meterSlot != nil) }

    /// Adds a clip placed on the lane, if it has audio effects that are on. `before` and `after` are how far it
    /// sounds past its start and end for transitions.
    mutating func add(_ clip: Clip, before: Time = .zero, after: Time = .zero, boost: Double = 1) {
        let effects = clip.audioEffects.filter(\.enabled)
        let boost = boost.isFinite ? Float(max(boost, 0)) : 1
        guard !effects.isEmpty || boost != 1 else { return }
        let range = TimeRange(start: clip.start - before, end: clip.end + after)
        guard !range.isEmpty else { return }
        pieces.append(Piece(range: range, clip: clip, effects: effects, boost: boost))
        pieces.sort { $0.range.start < $1.range.start }
    }
}

/// Runs a lane's program on its sound: for each stretch of samples, the effects of the clip playing then. Owns the
/// state of every clip's effects, made in `init` (off the audio thread); `render` and `reset` never allocate.
final class AudioLaneRenderer {
    let program: AudioLaneProgram
    let format: AudioFormat
    private let chains: [[AudioEffectUnit]]
    /// Pointers into the caller's channels, moved along for each stretch.
    private let stretch: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    init(_ program: AudioLaneProgram, format: AudioFormat) {
        self.program = program
        self.format = format
        chains = program.pieces.map { piece in piece.effects.map { AudioEffectUnit($0, format: format) } }
        stretch = .allocate(capacity: AudioFormat.maxChannels)
    }

    deinit { stretch.deallocate() }

    /// Forgets all sound held in the effects (echoes, reverb tails, compressor levels): after a seek.
    func reset() {
        for chain in chains { for unit in chain { unit.reset() } }
    }

    /// Processes `frames` samples of `count` channels in place. The first sample is at `start` on the lane's
    /// timeline and each next one `flicksPerSample` later. Samples where no clip with effects plays are left as
    /// they are.
    func render(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int, start: Time,
                flicksPerSample: Double) {
        let count = min(count, format.channels, AudioFormat.maxChannels)
        let pieces = program.pieces
        guard count > 0, frames > 0, flicksPerSample > 0, !pieces.isEmpty else { return }
        var i = 0
        while i < frames {
            let t = start + Time(flicks: Int64((Double(i) * flicksPerSample).rounded()))
            // The pieces starting at or before t.
            var low = 0, high = pieces.count
            while low < high {
                let mid = (low + high) / 2
                if pieces[mid].range.start <= t { low = mid + 1 } else { high = mid }
            }
            let p = low - 1
            guard p >= 0, pieces[p].range.contains(t) else {
                // Nothing to do until the next piece starts.
                guard low < pieces.count else { return }
                i += max(1, samples(from: t, to: pieces[low].range.start, flicksPerSample))
                continue
            }
            let n = min(frames - i, max(1, samples(from: t, to: pieces[p].range.end, flicksPerSample)))
            for c in 0..<count { stretch[c] = channels[c] + i }
            let sourceTime = pieces[p].sourceTime(at: t)
            let boost = pieces[p].boost
            if boost != 1 { for c in 0..<count { VectorOps.scale(stretch[c], boost, n) } }
            for unit in chains[p] { unit.run(at: sourceTime, stretch, count: count, frames: n) }
            i += n
        }
    }

    /// How many samples from `a` until reaching `b`.
    private func samples(from a: Time, to b: Time, _ flicksPerSample: Double) -> Int {
        Int((Double((b - a).flicks) / flicksPerSample).rounded(.up))
    }
}
