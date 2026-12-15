import Foundation

// "Enhance voice": one-click clean-up of a spoken recording (a game commentary, a Discord or headset track), like
// Premiere's Enhance Speech, but all on the device with plain DSP. One `strength` (0 the sound untouched, 1 the full
// clean-up; keyframable) turns a fixed chain; the `VoiceMic` on the effect tunes it for the kind of microphone.
//
// The chain, in order: hum removal (50 or 60 Hz and harmonics, found by itself), a rumble high pass, plosive
// softening, noise reduction with a light de-reverb (one short-time spectrum pass, SpectralDenoise.swift), a voice
// EQ (less mud, warmth for thin mics, presence, air), a de-esser (DeEssHum.swift), mouth-click softening, a slow
// leveller, a gentle compressor and a peak limiter (MixRouting.swift). On a clip it is an `AudioEffect` of kind
// `.enhanceVoice` whose `voiceMic` says which microphone.

/// The kind of microphone a voice was recorded with: each tunes "Enhance voice" a little differently.
public enum VoiceMic: String, Codable, CaseIterable, Sendable {
    /// Unknown or a decent microphone: the middle of the road.
    case general
    /// A gaming headset's boom mic: close, boomy, pops and mouth noises, little room.
    case headset
    /// A USB or desk microphone a little way off: keyboard, room and some echo.
    case deskMic
    /// A laptop's built-in microphone: thin, far, fan noise and a lot of room.
    case laptop
    /// A phone's microphone (a call, a phone recording): narrow and already processed.
    case phone

    public var title: String {
        switch self {
        case .general: return "General"
        case .headset: return "Headset"
        case .deskMic: return "Desk mic"
        case .laptop: return "Laptop mic"
        case .phone: return "Phone"
        }
    }

    /// One line for menus.
    public var summary: String {
        switch self {
        case .general: return "Balanced clean-up for most microphones."
        case .headset: return "Less boom, pops and mouth clicks from a gaming headset."
        case .deskMic: return "Less keyboard, room and echo from a desk or USB mic."
        case .laptop: return "Fuller and cleaner sound from a laptop's built-in mic, with less fan noise and echo."
        case .phone: return "Fuller, clearer voice from a phone or a call, without brightening the hiss."
        }
    }

    /// An SF Symbol name.
    public var symbol: String {
        switch self {
        case .general: return "mic"
        case .headset: return "headphones"
        case .deskMic: return "music.mic"
        case .laptop: return "laptopcomputer"
        case .phone: return "iphone"
        }
    }

    public var recipe: VoiceEnhanceRecipe { VoiceEnhanceRecipe.of(self) }
}

/// What "Enhance voice" does at strength 1 for a microphone. Every stage is scaled by the strength.
public struct VoiceEnhanceRecipe: Hashable, Sendable {
    /// Hum removal's depth (0…1).
    public var hum: Double
    /// The rumble high pass, Hz.
    public var rumble: Double
    /// Plosive softening: how much of a "p"/"b" thump's low end is taken off (0…1).
    public var plosive: Double
    /// Noise reduction (`SpectralDenoiser.amount`) and de-reverb (`SpectralDenoiser.dereverb`), 0…1.
    public var noise: Double
    public var dereverb: Double
    /// Bells and shelves, dB.
    public var mud: Double, mudFrequency: Double
    /// A low shelf at 200 Hz (body for thin mics), dB.
    public var warmth: Double
    public var presence: Double, presenceFrequency: Double
    /// A high shelf at 10 kHz, dB.
    public var air: Double
    /// The de-esser's share (0…1) and its threshold (dB of the band above 5.5 kHz).
    public var deEss: Double, deEssThreshold: Double
    /// Mouth-click softening (0…1).
    public var clicks: Double
    /// The leveller's reach, dB up or down (it rides each phrase towards the voice's own long-term level).
    public var level: Double
    /// The compressor: threshold dB and ratio. What it and the other stages take off the voice's loudness is put
    /// back slowly afterwards, so the voice ends up about as loud as it came in.
    public var threshold: Double, ratio: Double

    public init(hum: Double, rumble: Double, plosive: Double, noise: Double, dereverb: Double, mud: Double,
                mudFrequency: Double, warmth: Double, presence: Double, presenceFrequency: Double, air: Double,
                deEss: Double, deEssThreshold: Double, clicks: Double, level: Double, threshold: Double,
                ratio: Double) {
        self.hum = hum; self.rumble = rumble; self.plosive = plosive; self.noise = noise; self.dereverb = dereverb
        self.mud = mud; self.mudFrequency = mudFrequency; self.warmth = warmth; self.presence = presence
        self.presenceFrequency = presenceFrequency; self.air = air; self.deEss = deEss
        self.deEssThreshold = deEssThreshold; self.clicks = clicks; self.level = level; self.threshold = threshold
        self.ratio = ratio
    }

    static func of(_ mic: VoiceMic) -> VoiceEnhanceRecipe {
        let general = VoiceEnhanceRecipe(hum: 1, rumble: 80, plosive: 0.6, noise: 0.6, dereverb: 0.35, mud: -3,
                                         mudFrequency: 300, warmth: 0, presence: 4, presenceFrequency: 4000,
                                         air: 2.5, deEss: 1, deEssThreshold: -33, clicks: 0.5, level: 8,
                                         threshold: -22, ratio: 3)
        var r = general
        switch mic {
        case .general:
            break
        case .headset:
            // Close to the mouth: boomy (proximity effect), pops and lip noise, hardly any room.
            r.rumble = 150; r.plosive = 0.9; r.noise = 0.55; r.dereverb = 0.15; r.mud = -4.5; r.mudFrequency = 280
            r.presence = 3; r.presenceFrequency = 3500; r.air = 1.5; r.clicks = 0.75
        case .deskMic:
            r.noise = 0.65; r.dereverb = 0.5; r.presence = 3; r.air = 2; r.plosive = 0.5; r.clicks = 0.4
        case .laptop:
            // Far and thin, with a fan: more noise and room taken out, body put back.
            r.rumble = 110; r.noise = 0.8; r.dereverb = 0.6; r.mud = -1.5; r.mudFrequency = 350; r.warmth = 3
            r.presence = 3; r.presenceFrequency = 3000; r.air = 1; r.plosive = 0.3; r.clicks = 0.3; r.level = 10
            r.ratio = 3.5
        case .phone:
            // Already narrow and processed: no air (it would only lift the hiss), some body back.
            r.rumble = 100; r.noise = 0.65; r.dereverb = 0.4; r.mud = -2; r.warmth = 2; r.presence = 2.5
            r.presenceFrequency = 3000; r.air = 0; r.deEss = 0.7; r.clicks = 0.4; r.ratio = 2.5
        }
        return r
    }
}

// MARK: The model

extension AudioEffect {
    /// An "Enhance voice" effect for a microphone, at a strength (0…1, kept in range).
    public init(id: UUID = UUID(), voiceMic: VoiceMic, strength: Double = VoiceEnhancer.defaultStrength) {
        self.init(id: id, kind: .enhanceVoice)
        self.voiceMic = voiceMic
        if let p = AudioEffectKind.enhanceVoice.parameter("strength"), strength.isFinite {
            parameters["strength"] = Animatable(value: p.clamp(strength))
        }
    }
}

extension Project {
    /// One click: gives a clip's sound "Enhance voice" at `strength` (0…1). A clip that already has one keeps it
    /// (the first, when there are several): its strength is set (keyframes on the strength are replaced by the one
    /// value) and, when `mic` is given, its microphone. A new one goes after the clip's other audio effects, with
    /// `mic` or `.general`. Only for clips that play their own sound (`soundClip(for:)` finds a picture's sound).
    @discardableResult
    public mutating func enhanceVoice(_ clipID: UUID, strength: Double, mic: VoiceMic? = nil) throws -> AudioEffect {
        guard strength.isFinite, let p = AudioEffectKind.enhanceVoice.parameter("strength") else {
            throw EditError.outOfRange
        }
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard playsOwnSound(tracks[at.track].clips[at.clip]) else { throw EditError.noSound }
        if let e = tracks[at.track].clips[at.clip].audioEffects.firstIndex(where: { $0.kind == .enhanceVoice }) {
            var effect = tracks[at.track].clips[at.clip].audioEffects[e]
            effect.enabled = true
            effect.parameters["strength"] = Animatable(value: p.clamp(strength))
            if let mic { effect.voiceMic = mic }
            tracks[at.track].clips[at.clip].audioEffects[e] = effect
            return effect
        }
        let effect = AudioEffect(voiceMic: mic ?? .general, strength: strength)
        tracks[at.track].clips[at.clip].audioEffects.append(effect)
        return effect
    }

    /// Changes which microphone an "Enhance voice" effect is tuned for (its strength and keyframes stay).
    public mutating func setVoiceMic(_ mic: VoiceMic, of effectID: UUID, in clipID: UUID) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        guard tracks[at.track].clips[at.clip].audioEffects[at.effect].kind == .enhanceVoice else {
            throw EditError.outOfRange
        }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].voiceMic = mic
    }

    /// The clips that play the sound of some clips (a picture's linked sound clip, the clip itself for a sound),
    /// each once, in the order given; with `wholeTracks`, every such clip on those clips' tracks too (in timeline
    /// order). For "Make voice level".
    public func voiceClips(for clipIDs: [UUID], wholeTracks: Bool = false) -> [UUID] {
        var out: [UUID] = [], seen = Set<UUID>()
        func add(_ id: UUID) {
            if let sound = soundClip(for: id), seen.insert(sound.id).inserted { out.append(sound.id) }
        }
        for id in clipIDs {
            if wholeTracks, let t = tracks.firstIndex(where: { $0.clips.contains { $0.id == id } }) {
                for clip in tracks[t].clips { add(clip.id) }
            } else {
                add(id)
            }
        }
        return out
    }
}

// MARK: Make voice level

/// "Make voice level": the clip gain that brings voice clips to one loudness. The clip gain plays before the
/// clip's audio effects, which may compress (Enhance voice does), so the engine measures, changes the gain, and
/// measures again until it is within `tolerance` (at most `passes` measurements).
public enum VoiceLevel {
    /// LUFS: the usual target for speech (podcasts, voice over game sound).
    public static let defaultTarget = -16.0
    /// The targets offered.
    public static let targetRange: ClosedRange<Double> = -30 ... -10
    /// LU: close enough.
    public static let tolerance = 0.5
    public static let passes = 3
    /// The most a correction may change a clip's gain in one go, dB.
    public static let stepRange: ClosedRange<Double> = -30...24

    /// The change of clip gain (dB) that should bring a measurement to `target`; nil for silence, or when it is
    /// already within `tolerance`.
    public static func correction(_ measured: LoudnessReport, target: Double) -> Double? {
        guard let integrated = measured.integrated, integrated.isFinite, target.isFinite else { return nil }
        let t = min(max(target, targetRange.lowerBound), targetRange.upperBound)
        let change = t - integrated
        guard abs(change) > tolerance else { return nil }
        return min(max(change, stepRange.lowerBound), stepRange.upperBound)
    }
}

// MARK: Running it

/// Finds mains hum in a sound: narrow bands (3 Hz) at 50 Hz and three harmonics and at 60 Hz and three harmonics,
/// each against the two bands 5 Hz either side of it. Speech, music and noise put about as much beside each band
/// as in it (a voice's harmonics sweep through such narrow bands); a steady hum puts many times more in it. Each
/// family's `weight` (0…1) comes up within about a second when it stands out and goes down slowly (seconds), so it
/// stays on through speech. Mono, one sample at a time; never allocates.
public struct HumDetector: Sendable {
    public static let bands = 4
    /// Per family: the bands, then below and above each.
    private var sections: [BiquadSection]
    private var memory: [BiquadMemory]
    private var energy = (hum50: 0.0, side50: 0.0, hum60: 0.0, side60: 0.0)
    private let smooth: Double
    /// How much of each family is there now (0…1).
    public private(set) var weight50 = 0.0, weight60 = 0.0

    public init(sampleRate: Double) {
        var s: [BiquadSection] = []
        for base in [50.0, 60.0] {
            for offset in [0.0, -5, 5] {
                for h in 1...Self.bands {
                    let f = base * Double(h) + offset
                    s.append(.bandPass(frequency: f, q: f / 3, sampleRate: sampleRate))
                }
            }
        }
        sections = s
        memory = Array(repeating: BiquadMemory(), count: s.count)
        smooth = 1 - exp(-1 / (0.2 * sampleRate))
    }

    public mutating func reset() {
        for i in memory.indices { memory[i] = BiquadMemory() }
        energy = (0, 0, 0, 0)
        // The weights are about the recording, not where it plays from: they stay.
    }

    /// One sample.
    @inline(__always)
    public mutating func run(_ x: Double) {
        let b = Self.bands
        var e = (0.0, 0.0, 0.0, 0.0)
        for k in 0..<b {
            var y = memory[k].run(x, sections[k]); e.0 += y * y
            y = memory[b + k].run(x, sections[b + k]); e.1 += y * y
            y = memory[2 * b + k].run(x, sections[2 * b + k]); e.1 += y * y
            y = memory[3 * b + k].run(x, sections[3 * b + k]); e.2 += y * y
            y = memory[4 * b + k].run(x, sections[4 * b + k]); e.3 += y * y
            y = memory[5 * b + k].run(x, sections[5 * b + k]); e.3 += y * y
        }
        func follow(_ v: inout Double, _ to: Double) {
            v += (to - v) * smooth
            if v < 1e-30 { v = 0 }
        }
        follow(&energy.hum50, e.0); follow(&energy.side50, e.1 / 2)
        follow(&energy.hum60, e.2); follow(&energy.side60, e.3 / 2)
    }

    /// Moves the weights on by `samples` samples (call once per control step).
    public mutating func update(samples: Int, sampleRate: Double) {
        guard energy.hum50 + energy.hum60 > 1e-14 else { return }   // silence says nothing
        func target(_ e: Double, _ side: Double, _ other: Double) -> Double {
            // The weaker family is the stronger one leaking into the other's bands.
            guard e >= other else { return 0 }
            let r = e / max(side, 1e-20)
            let x = min(max((r - 2.5) / 2.5, 0), 1)
            return x * x * (3 - 2 * x)
        }
        let t50 = target(energy.hum50, energy.side50, energy.hum60)
        let t60 = target(energy.hum60, energy.side60, energy.hum50)
        let n = Double(samples)
        let rise = 1 - exp(-n / (0.3 * sampleRate)), fall = 1 - exp(-n / (6 * sampleRate))
        weight50 += (t50 - weight50) * (t50 > weight50 ? rise : fall)
        weight60 += (t60 - weight60) * (t60 > weight60 ? rise : fall)
        if weight50 > 0.999 { weight50 = 1 }
        if weight60 > 0.999 { weight60 = 1 }
    }

    /// 50, 60 or nil.
    public var detected: Double? {
        let w = max(weight50, weight60)
        guard w > 0.5 else { return nil }
        return weight50 >= weight60 ? 50 : 60
    }
}

/// "Enhance voice" with its memory, ready to run on planar sound in place (the engine's tap; tests and other ports
/// call it directly). Everything is made in `init`; `process` never allocates or locks.
///
/// The sound comes out `latency` samples late (the noise reduction's frame, about 21 ms at 48 kHz) at every
/// strength, so a strength that moves never makes the sound jump. The strength is glided over about 40 ms and the
/// stages follow it every `controlStep` samples; below 0.25 the result also crossfades to the (delayed) sound
/// itself, and at exactly 0 the output is the input delayed by `latency`, bit for bit.
public final class VoiceEnhancer {
    public static let defaultStrength = 0.7
    /// How often the stages' settings are worked out again, in samples.
    public static let controlStep = 16
    /// Below this strength the result also crossfades to the sound itself.
    public static let blend = 0.25
    /// The limiter's ceiling, dBFS.
    public static let ceiling = -1.0

    public let mic: VoiceMic
    public let recipe: VoiceEnhanceRecipe
    public let sampleRate: Double
    public let channels: Int
    public var latency: Int { denoiser.latency }

    private var target = 0.0
    private var now = 0.0
    private var configured = false
    private var computed = Double.nan
    private var weight = 0.0

    private let hum50: DeHummer, hum60: DeHummer
    private var humDetector: HumDetector
    private let denoiser: SpectralDenoiser
    private let deEsser: DeEsser
    private let limiter: PeakLimiter

    // Filters: rumble, mud, warmth, presence, air; per channel.
    private static let sectionCount = 5
    private var sections: [BiquadSection]
    private let memory: UnsafeMutablePointer<BiquadMemory>
    /// Per channel: the one-pole low band for plosives (150 Hz) and for mouth clicks (3 kHz).
    private let plosiveLow: UnsafeMutablePointer<Double>
    private let clickLow: UnsafeMutablePointer<Double>
    private let plosiveCoefficient: Double, clickCoefficient: Double
    private var plosiveFast: EnvelopeFollower, plosiveSlow: EnvelopeFollower, fullFast: EnvelopeFollower
    private var clickFast: EnvelopeFollower, clickSlow: EnvelopeFollower
    private var plosiveGain = 0.0, clickGain = 0.0
    private let plosiveAttack: Double, plosiveRelease: Double, clickAttack: Double, clickRelease: Double

    // Leveller and compressor (all channels share their gain).
    private var meanSquare = 0.0
    private let meanSquareSmooth: Double
    private var longTerm = Double.nan
    private var levelDb = 0.0
    private var compressorEnvelope: EnvelopeFollower
    // Loudness kept: the voice's long-term level going in and coming out of the stages (while it speaks), and the
    // gain that puts back what they took off.
    private var inSquare = 0.0, outSquare = 0.0
    private var inLong = Double.nan, outLong = Double.nan
    private var speaking = 0.0
    private var keepDb = 0.0

    /// The delayed sound itself, per channel (`latency` samples, a ring).
    private let dryLine: UnsafeMutablePointer<Float>
    private var dryAt = 0
    /// Per channel, one control step: the delayed dry sound, the sound before the de-esser.
    private let dry: UnsafeMutablePointer<Float>
    private let before: UnsafeMutablePointer<Float>
    private let pointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let glide: Double
    private var previous = Array(repeating: BiquadSection.identity, count: VoiceEnhancer.sectionCount)

    /// `recipe`: the mic's own when nil (another for experiments and tests).
    public init(mic: VoiceMic = .general, recipe: VoiceEnhanceRecipe? = nil, sampleRate: Double, channels: Int,
                transform: SpectralTransform? = nil) {
        self.mic = mic
        self.recipe = recipe ?? mic.recipe
        let sr = sampleRate > 0 ? sampleRate : 48_000
        self.sampleRate = sr
        self.channels = max(1, channels)
        let n = self.channels
        hum50 = DeHummer(sampleRate: sr, channels: n)
        hum60 = DeHummer(sampleRate: sr, channels: n)
        hum50.set(frequency: 50, harmonics: Double(DeHummer.maxHarmonics), amount: 0)
        hum60.set(frequency: 60, harmonics: Double(DeHummer.maxHarmonics), amount: 0)
        humDetector = HumDetector(sampleRate: sr)
        denoiser = SpectralDenoiser(sampleRate: sr, channels: n, transform: transform)
        denoiser.amount = 0
        deEsser = DeEsser(sampleRate: sr, channels: n)
        deEsser.set(frequency: 5500, threshold: self.recipe.deEssThreshold, range: 10)
        limiter = PeakLimiter(sampleRate: sr)
        limiter.set(ceiling: Self.ceiling, releaseMs: 80, inputGain: 0)
        sections = Array(repeating: .identity, count: Self.sectionCount)
        memory = .allocate(capacity: Self.sectionCount * n)
        memory.initialize(repeating: BiquadMemory(), count: Self.sectionCount * n)
        plosiveLow = .allocate(capacity: n); plosiveLow.initialize(repeating: 0, count: n)
        clickLow = .allocate(capacity: n); clickLow.initialize(repeating: 0, count: n)
        plosiveCoefficient = 1 - exp(-2 * Double.pi * 150 / sr)
        clickCoefficient = 1 - exp(-2 * Double.pi * 3000 / sr)
        plosiveFast = EnvelopeFollower(attack: 0.001, release: 0.03, sampleRate: sr)
        plosiveSlow = EnvelopeFollower(attack: 0.15, release: 0.3, sampleRate: sr)
        fullFast = EnvelopeFollower(attack: 0.001, release: 0.03, sampleRate: sr)
        clickFast = EnvelopeFollower(attack: 0.00005, release: 0.002, sampleRate: sr)
        clickSlow = EnvelopeFollower(attack: 0.02, release: 0.06, sampleRate: sr)
        plosiveAttack = 1 - exp(-1 / (0.002 * sr)); plosiveRelease = 1 - exp(-1 / (0.06 * sr))
        clickAttack = 1 - exp(-1 / (0.0002 * sr)); clickRelease = 1 - exp(-1 / (0.006 * sr))
        meanSquareSmooth = 1 - exp(-1 / (0.3 * sr))
        compressorEnvelope = EnvelopeFollower(attack: 0.004, release: 0.15, sampleRate: sr)
        let delay = max(1, denoiser.latency)
        dryLine = .allocate(capacity: delay * n); dryLine.initialize(repeating: 0, count: delay * n)
        dry = .allocate(capacity: Self.controlStep * n); dry.initialize(repeating: 0, count: Self.controlStep * n)
        before = .allocate(capacity: Self.controlStep * n); before.initialize(repeating: 0, count: Self.controlStep * n)
        pointers = .allocate(capacity: n)
        pointers.initialize(repeating: dry, count: n)
        glide = 1 - exp(-1 / (0.04 * sr))
    }

    deinit {
        memory.deallocate(); plosiveLow.deallocate(); clickLow.deallocate()
        dryLine.deallocate(); dry.deallocate(); before.deallocate(); pointers.deallocate()
    }

    /// The hum found so far: 50, 60 or nil.
    public var detectedHum: Double? { humDetector.detected }

    /// Strength 0…1 (kept in range; not finite counts as 0). The first call sets it at once; later ones glide.
    public func set(strength: Double) {
        target = strength.isFinite ? min(max(strength, 0), 1) : 0
        if !configured { now = target; weight = Self.weight(now); configured = true }
    }

    /// A learned noise profile for the noise reduction (nil: it follows the noise floor by itself). Off the audio
    /// thread.
    public func setProfile(_ noise: NoiseProfile?) { denoiser.setProfile(noise) }

    /// Forgets the sound so far (a seek) and jumps to the strength. What it learnt about the recording (the
    /// noise floor, the hum, the voice's long-term level) stays.
    public func reset() {
        hum50.reset(); hum60.reset(); humDetector.reset()
        denoiser.reset(); deEsser.reset(); limiter.reset()
        memory.update(repeating: BiquadMemory(), count: Self.sectionCount * channels)
        plosiveLow.update(repeating: 0, count: channels); clickLow.update(repeating: 0, count: channels)
        plosiveFast.reset(); plosiveSlow.reset(); fullFast.reset(); clickFast.reset(); clickSlow.reset()
        plosiveGain = 0; clickGain = 0
        meanSquare = 0; levelDb = 0; inSquare = 0; outSquare = 0
        compressorEnvelope.reset()
        dryLine.update(repeating: 0, count: max(1, latency) * channels)
        dryAt = 0
        now = target
        weight = Self.weight(now)
        computed = .nan
    }

    /// How much of the processed sound is heard at a strength.
    static func weight(_ s: Double) -> Double {
        guard s < blend else { return 1 }
        let x = s / blend
        return x * x * (3 - 2 * x)
    }

    private func computeSections() {
        let s = now, r = recipe, sr = sampleRate
        computed = s
        sections[0] = .highPass(frequency: 20 * pow(r.rumble / 20, s), sampleRate: sr)
        sections[1] = MoodFilters.peak(frequency: r.mudFrequency, q: 1, gain: r.mud * s, sampleRate: sr)
        sections[2] = MoodFilters.lowShelf(frequency: 200, gain: r.warmth * s, sampleRate: sr)
        sections[3] = MoodFilters.peak(frequency: r.presenceFrequency, q: 0.8, gain: r.presence * s, sampleRate: sr)
        sections[4] = .highShelf(frequency: 10_000, gain: r.air * s, sampleRate: sr)
        denoiser.amount = r.noise * s
        denoiser.dereverb = r.dereverb * s
    }

    /// In place, planar; `count` channels of `frames` samples. The output is `latency` samples late.
    public func process(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let n = min(count, channels)
        guard n > 0, frames > 0 else { return }
        if !configured { set(strength: 0) }
        var start = 0
        while start < frames {
            let m = min(Self.controlStep, frames - start)
            for c in 0..<n { pointers[c] = data[c] + start }
            runStep(n, m)
            start += m
        }
    }

    /// Arrays, for tests: one channel processed with the delay taken out (same length).
    public func processWhole(_ mono: [Float]) -> [Float] {
        var data = mono + [Float](repeating: 0, count: latency)
        let p = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 1)
        defer { p.deallocate() }
        data.withUnsafeMutableBufferPointer { b in
            p[0] = b.baseAddress!
            process(p, count: 1, frames: b.count)
        }
        return Array(data[latency...])
    }

    /// One control step of `m` samples of `n` channels at `pointers`.
    private func runStep(_ n: Int, _ m: Int) {
        let step = Self.controlStep, delay = max(1, latency)
        // The sound itself, delayed to line up with the processed sound; and the input made safe.
        var at = dryAt
        for i in 0..<m {
            for c in 0..<n {
                let x = pointers[c][i]
                let line = dryLine + c * delay
                dry[c * step + i] = line[at]
                line[at] = x.isFinite ? x : 0
                if !x.isFinite { pointers[c][i] = 0 }
            }
            at = at + 1 == delay ? 0 : at + 1
        }
        dryAt = at
        for i in 0..<m {
            var e = 0.0
            for c in 0..<n { let x = Double(pointers[c][i]); e += x * x }
            inSquare += (e / Double(n) - inSquare) * meanSquareSmooth
        }

        // The strength, glided; the stages follow it.
        let s0 = now
        now += (target - now) * (1 - pow(1 - glide, Double(m)))
        if abs(now - target) < 1e-6 { now = target }
        let w0 = weight, w1 = Self.weight(now)
        weight = w1
        let s = now

        // Hum: found on the input, then notched.
        for i in 0..<m {
            var mono = 0.0
            for c in 0..<n { mono += Double(pointers[c][i]) }
            humDetector.run(mono / Double(n))
        }
        humDetector.update(samples: m, sampleRate: sampleRate)
        let moving = computed.isFinite && s != computed
        if moving {
            for k in 0..<Self.sectionCount { previous[k] = sections[k] }
        }
        if s != computed { computeSections() }
        // Avoid a gain step at each control boundary when automating a high shelf or a rumble filter.
        func section(_ k: Int, at i: Int) -> BiquadSection {
            let b = sections[k]
            guard moving else { return b }
            let a = previous[k]
            let t = Double(i + 1) / Double(m)
            return BiquadSection(b0: a.b0 + (b.b0 - a.b0) * t, b1: a.b1 + (b.b1 - a.b1) * t,
                                  b2: a.b2 + (b.b2 - a.b2) * t, a1: a.a1 + (b.a1 - a.a1) * t,
                                  a2: a.a2 + (b.a2 - a.a2) * t)
        }
        let hum = min(1, 2 * s) * recipe.hum
        hum50.set(frequency: 50, harmonics: Double(DeHummer.maxHarmonics), amount: humDetector.weight50 * hum)
        hum60.set(frequency: 60, harmonics: Double(DeHummer.maxHarmonics), amount: humDetector.weight60 * hum)
        hum50.process(UnsafePointer(pointers), count: n, frames: m)
        hum60.process(UnsafePointer(pointers), count: n, frames: m)

        // Rumble, then plosives: a sudden thump whose low end outweighs the rest loses some of that low end.
        let plosiveDepth = recipe.plosive * s * 0.8
        for i in 0..<m {
            var full = 0.0, low = 0.0
            for c in 0..<n {
                let y = memory[c * Self.sectionCount].run(Double(pointers[c][i]), section(0, at: i))
                plosiveLow[c] += (y - plosiveLow[c]) * plosiveCoefficient
                if abs(plosiveLow[c]) < 1e-20 { plosiveLow[c] = 0 }
                pointers[c][i] = Float(y)
                full = max(full, abs(y)); low = max(low, abs(plosiveLow[c]))
            }
            let fast = plosiveFast.run(low), slow = plosiveSlow.run(low), whole = fullFast.run(full)
            var wanted = 0.0
            if plosiveDepth > 0, fast > 0.003 {
                let burst = min(max((fast / (slow + 1e-9) - 1.8) / 1.5, 0), 1)
                let share = min(max((fast / (whole + 1e-9) - 0.55) / 0.3, 0), 1)
                wanted = plosiveDepth * burst * share
            }
            plosiveGain += (wanted - plosiveGain) * (wanted > plosiveGain ? plosiveAttack : plosiveRelease)
            if plosiveGain > 1e-6 {
                for c in 0..<n { pointers[c][i] = Float(Double(pointers[c][i]) - plosiveGain * plosiveLow[c]) }
            }
        }

        // Noise and room.
        denoiser.process(UnsafePointer(pointers), count: n, frames: m)

        // Voice EQ.
        for c in 0..<n {
            let x = pointers[c], base = c * Self.sectionCount
            for i in 0..<m {
                var y = Double(x[i])
                for k in 1..<Self.sectionCount { y = memory[base + k].run(y, section(k, at: i)) }
                x[i] = Float(y)
            }
        }

        // De-esser, mixed in with the strength.
        let deEss = Float(recipe.deEss * s)
        for c in 0..<n { (before + c * step).update(from: pointers[c], count: m) }
        deEsser.process(UnsafePointer(pointers), count: n, frames: m)
        for c in 0..<n {
            let b = before + c * step, x = pointers[c]
            for i in 0..<m { x[i] = b[i] + (x[i] - b[i]) * deEss }
        }

        // Mouth clicks: a sharp spike in the top end, far above what is around it, loses most of that top end.
        let clickDepth = recipe.clicks * s * 0.8
        for i in 0..<m {
            var high = 0.0
            for c in 0..<n {
                let x = Double(pointers[c][i])
                clickLow[c] += (x - clickLow[c]) * clickCoefficient
                if abs(clickLow[c]) < 1e-20 { clickLow[c] = 0 }
                high = max(high, abs(x - clickLow[c]))
            }
            let fast = clickFast.run(high), slow = clickSlow.run(high)
            var wanted = 0.0
            if clickDepth > 0, fast > 0.002 {
                wanted = clickDepth * min(max((fast / (slow + 1e-9) - 3) / 3, 0), 1)
            }
            clickGain += (wanted - clickGain) * (wanted > clickGain ? clickAttack : clickRelease)
            if clickGain > 1e-6 {
                for c in 0..<n {
                    let x = Double(pointers[c][i])
                    pointers[c][i] = Float(x - clickGain * (x - clickLow[c]))
                }
            }
        }

        // Leveller: rides each phrase towards the voice's own long-term level (pauses leave it where it is).
        for i in 0..<m {
            var e = 0.0
            for c in 0..<n { let x = Double(pointers[c][i]); e += x * x }
            meanSquare += (e / Double(n) - meanSquare) * meanSquareSmooth
        }
        let short = 10 * log10(max(meanSquare, 1e-12))
        let reach = recipe.level * s
        var wantedLevel = levelDb
        if short > -50 {
            longTerm = longTerm.isNaN ? short : longTerm + (short - longTerm) * (1 - exp(-Double(m) / (8 * sampleRate)))
            wantedLevel = min(max(longTerm - short, -reach), reach)
        }
        wantedLevel = min(max(wantedLevel, -reach), reach)
        let level0 = levelDb
        levelDb += (wantedLevel - levelDb) * (1 - exp(-Double(m) / (0.5 * sampleRate)))

        // Compressor (soft knee) with the leveller's gain, all channels alike.
        let threshold = recipe.threshold
        let knee = 6.0
        for i in 0..<m {
            let t = Double(i + 1) / Double(m)
            // Step changes to the compressor ratio can make audible ticks during automation.
            let ratio = 1 + (recipe.ratio - 1) * (s0 + (s - s0) * t)
            let level = level0 + (levelDb - level0) * t
            let g0 = pow(10, level / 20)
            var peak = 0.0
            for c in 0..<n { peak = max(peak, abs(Double(pointers[c][i]) * g0)) }
            let env = compressorEnvelope.run(peak)
            var reduction = 0.0
            if ratio > 1.0001, env > 1e-6 {
                let over = 20 * log10(env) - threshold
                let kneed = 2 * over < -knee ? 0 : (2 * abs(over) <= knee ? (over + knee / 2) * (over + knee / 2) / (2 * knee) : over)
                reduction = kneed * (1 - 1 / ratio)
            }
            let g = Float(g0 * pow(10, -reduction / 20))
            var e = 0.0
            for c in 0..<n { pointers[c][i] *= g; let y = Double(pointers[c][i]); e += y * y }
            outSquare += (e / Double(n) - outSquare) * meanSquareSmooth
        }

        // Loudness kept: while the voice speaks (well above the pauses), its level in and out are followed (a
        // running mean over the first three seconds, then a three-second memory); the difference comes back slowly.
        let inDb = 10 * log10(max(inSquare, 1e-12)), outDb = 10 * log10(max(outSquare, 1e-12))
        if inDb > -50, inLong.isNaN || inDb > inLong - 15 {
            speaking += Double(m)
            let a = max(Double(m) / (3 * sampleRate), Double(m) / speaking)
            inLong = inLong.isNaN ? inDb : inLong + (inDb - inLong) * a
            outLong = outLong.isNaN ? outDb : outLong + (outDb - outLong) * a
        }
        let keep0 = keepDb
        if !inLong.isNaN {
            // Headset pops can dominate the measured input and falsely inflate make-up gain.
            let wanted = min(max(inLong - outLong, -12), mic == .headset ? 8 : 12)
            keepDb += (wanted - keepDb) * (1 - exp(-Double(m) / (0.7 * sampleRate)))
        }
        if keep0 != 0 || keepDb != 0 {
            for i in 0..<m {
                let g = Float(pow(10, (keep0 + (keepDb - keep0) * Double(i + 1) / Double(m)) / 20))
                for c in 0..<n { pointers[c][i] *= g }
            }
        }

        // Peaks.
        limiter.process(UnsafePointer(pointers), count: n, frames: m)

        // Crossfade with the sound itself (exactly it at 0).
        for c in 0..<n {
            let x = pointers[c], d = dry + c * step
            if w0 == 0 && w1 == 0 {
                x.update(from: d, count: m)
                continue
            }
            for i in 0..<m {
                let w = Float(w0 + (w1 - w0) * Double(i + 1) / Double(m))
                var y = w == 1 ? x[i] : d[i] + (x[i] - d[i]) * w
                if !y.isFinite { y = 0 }
                x[i] = y
            }
        }
    }
}
