import Combine
import EditorCore
import Foundation
import os

/// Where each lane's effects tap leaves how loud its sound was, for the meters. AVFoundation has no tap on the
/// finished mix, so the lanes are added up here: peaks add (the worst case, so a meter never shows less than the
/// mix can reach), RMS and loudness add as power (right for sounds that aren't the same). With one track playing
/// it is exact.
///
/// Slots can also belong to a mixer strip (a track or a submix, `slot(for:)`): those are added up the same way per
/// strip, after that strip's fader and pan, for the mixer's strip meters (`AudioMeters.strips`).
///
/// The audio thread only ever *tries* the lock: when the screen is reading just then, that block's numbers are
/// left out (a 20 Hz meter doesn't miss them). Nothing here allocates on the audio thread.
final class AudioMeterBus: @unchecked Sendable {
    static let maxSlots = 256

    struct Slot {
        var peak: (Float, Float) = (0, 0)
        var squares: (Double, Double) = (0, 0)
        var frames = 0
        /// The lane's weighted mean square over its last 400 ms (BS.1770 momentary), already K-weighted.
        var momentaryPower = 0.0
        /// nil: the master (the finished lane).
        var strip: MixStrip? = nil
    }

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let slots: UnsafeMutablePointer<Slot>
    private var used = 0

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        slots = .allocate(capacity: Self.maxSlots)
        slots.initialize(repeating: Slot(), count: Self.maxSlots)
    }

    deinit {
        slots.deallocate()
        lock.deallocate()
    }

    /// A slot for one lane of a new timeline (made when the timeline is built, on the main thread); nil when all
    /// are taken (that lane then isn't metered). Slots go round: an old timeline's lane still playing for a
    /// moment shares one with the new one.
    func slot(for strip: MixStrip? = nil) -> Int? {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let s = used % Self.maxSlots
        used += 1
        slots[s] = Slot()
        slots[s].strip = strip == .master ? nil : strip
        return s
    }

    /// From the audio thread: one processed block of a lane. `channels` 1 (counted on both sides) or 2+ (the
    /// first two are left and right).
    func add(slot: Int, channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
             momentaryPower: Double) {
        guard count > 0, frames > 0, slot >= 0, slot < Self.maxSlots else { return }
        var peak: (Float, Float) = (0, 0)
        var squares: (Double, Double) = (0, 0)
        for side in 0..<2 {
            let x = channels[min(side, count - 1)]
            var p: Float = 0, s = 0.0
            for i in 0..<frames {
                let v = x[i]
                p = max(p, abs(v))
                s += Double(v * v)
            }
            if side == 0 { peak.0 = p; squares.0 = s } else { peak.1 = p; squares.1 = s }
        }
        guard os_unfair_lock_trylock(lock) else { return }
        slots[slot].peak = (max(slots[slot].peak.0, peak.0), max(slots[slot].peak.1, peak.1))
        slots[slot].squares = (slots[slot].squares.0 + squares.0, slots[slot].squares.1 + squares.1)
        slots[slot].frames += frames
        slots[slot].momentaryPower = momentaryPower
        os_unfair_lock_unlock(lock)
    }

    /// Takes what came in since the last call (the main thread, about 20 times a second): the master, and each
    /// mixer strip that sent something. Lanes that sent nothing meanwhile aren't playing and count as silent.
    func take() -> (master: AudioLevels, strips: [MixStrip: AudioLevels]) {
        struct Sum {
            var peak: (Float, Float) = (0, 0)
            var squares: (Double, Double) = (0, 0)
            var power = 0.0
            var frames = 0
        }
        var master = Sum()
        var strips: [MixStrip: Sum] = [:]
        os_unfair_lock_lock(lock)
        for i in 0..<Self.maxSlots where slots[i].frames > 0 {
            let s = slots[i]
            var sum = s.strip.map { strips[$0] ?? Sum() } ?? master
            sum.peak = (sum.peak.0 + s.peak.0, sum.peak.1 + s.peak.1)
            // Each lane's mean square, added as power.
            sum.squares = (sum.squares.0 + s.squares.0 / Double(s.frames), sum.squares.1 + s.squares.1 / Double(s.frames))
            sum.power += s.momentaryPower
            sum.frames = max(sum.frames, s.frames)
            if let strip = s.strip { strips[strip] = sum } else { master = sum }
            let keep = s.strip
            slots[i] = Slot()
            slots[i].strip = keep
        }
        os_unfair_lock_unlock(lock)
        func db(_ linear: Double) -> Double { linear > 0 ? max(AudioLevels.floor, 20 * log10(linear)) : AudioLevels.floor }
        func levels(_ sum: Sum, loudness: Bool) -> AudioLevels {
            guard sum.frames > 0 else { return .silent }
            return AudioLevels(
                channels: [ChannelLevel(peak: db(Double(sum.peak.0)), rms: db(sqrt(sum.squares.0))),
                           ChannelLevel(peak: db(Double(sum.peak.1)), rms: db(sqrt(sum.squares.1)))],
                momentary: loudness && sum.power > 0 ? max(AudioLevels.floor, lufs(meanSquare: sum.power)) : nil)
        }
        return (levels(master, loudness: true), strips.mapValues { levels($0, loudness: false) })
    }
}

/// One channel of the meters, dBFS (at least `AudioLevels.floor`).
struct ChannelLevel: Hashable {
    var peak: Double
    var rms: Double
    /// At or over full scale since the last reading.
    var clipped: Bool { peak >= 0 }
}

/// The mix's level now: left and right, and the momentary loudness (LUFS, nil while silent).
struct AudioLevels: Hashable {
    static let floor = -90.0
    var channels: [ChannelLevel]
    var momentary: Double?

    static let silent = AudioLevels(channels: [ChannelLevel(peak: floor, rms: floor), ChannelLevel(peak: floor, rms: floor)],
                                    momentary: nil)
}

/// The meters for the screens: `levels` about 20 times a second while sound plays (left and right peak and RMS
/// in dBFS, momentary loudness in LUFS). Its own object, so the editor's other screens aren't redrawn 20 times a
/// second. `model.audioMeters`.
final class AudioMeters: ObservableObject {
    /// The master (the finished mix).
    @Published private(set) var levels = AudioLevels.silent
    /// Each track and submix strip heard since the last reading, after its fader and pan (no loudness); a strip
    /// that isn't there is silent: read them with `level(of:)`.
    @Published private(set) var strips: [MixStrip: AudioLevels] = [:]
    /// The highest peak since `resetPeakHold()` (dBFS), for a "peak hold" number.
    @Published private(set) var peakHold = AudioLevels.floor
    let bus = AudioMeterBus()
    private var timer: Timer?

    init() {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate() }

    func resetPeakHold() { peakHold = AudioLevels.floor }

    /// A mixer strip's level now (`.master`: `levels`).
    func level(of strip: MixStrip) -> AudioLevels { strip == .master ? levels : strips[strip] ?? .silent }

    private func tick() {
        let (now, strips) = bus.take()
        // Silence repeated isn't published again: nothing to redraw while paused.
        if now != levels { levels = now }
        if strips != self.strips { self.strips = strips }
        let top = now.channels.map(\.peak).max() ?? AudioLevels.floor
        if top > peakHold { peakHold = top }
    }
}
