import Foundation

// Sound moods: one-tap effects that make a sound seem to come from somewhere (behind a wall, under water, over a
// walkie-talkie, far away) or from someone else (a robot, a monster). Each is a chain of the blocks in MoodDSP.swift,
// all turned by one `amount` (0 the sound untouched, 1 the full mood; keyframe it to fade a mood in and out, like
// muffled hearing after an explosion coming back), with three advanced settings: `tone` (darker or brighter),
// `space` (less or more room) and `character` (less or more of what makes the mood: the wobble, the ringing, the
// crackle, the pitch). On a clip it is an `AudioEffect` of kind `.mood` whose `mood` says which.

/// The moods, in the order to offer them.
public enum SoundMood: String, Codable, CaseIterable, Sendable {
    // Muffled
    case behindWall, nextRoom, underwater, muffled, earRinging
    // Devices
    case phoneCall, walkieTalkie, megaphone, carRadio, smallSpeaker
    // Places
    case farAway, helmet, smallRoom, bigHall, cave, stadium
    // Voices
    case slowed, chipmunk, deepVoice, robot, alien, monster

    public enum Group: String, CaseIterable, Sendable {
        case muffled, devices, places, voices
        public var title: String {
            switch self {
            case .muffled: return "Muffled"
            case .devices: return "Devices"
            case .places: return "Places"
            case .voices: return "Voices"
            }
        }
    }

    public var group: Group {
        switch self {
        case .behindWall, .nextRoom, .underwater, .muffled, .earRinging: return .muffled
        case .phoneCall, .walkieTalkie, .megaphone, .carRadio, .smallSpeaker: return .devices
        case .farAway, .helmet, .smallRoom, .bigHall, .cave, .stadium: return .places
        case .slowed, .chipmunk, .deepVoice, .robot, .alien, .monster: return .voices
        }
    }

    public var title: String {
        switch self {
        case .behindWall: return "Behind a wall"
        case .nextRoom: return "Next room"
        case .underwater: return "Underwater"
        case .muffled: return "Muffled"
        case .earRinging: return "Ears ringing"
        case .phoneCall: return "Phone call"
        case .walkieTalkie: return "Walkie-talkie"
        case .megaphone: return "Megaphone"
        case .carRadio: return "Car radio"
        case .smallSpeaker: return "Small speaker"
        case .farAway: return "Far away"
        case .helmet: return "Inside a helmet"
        case .smallRoom: return "Small room"
        case .bigHall: return "Big hall"
        case .cave: return "Cave"
        case .stadium: return "Stadium"
        case .slowed: return "Slowed and dreamy"
        case .chipmunk: return "Chipmunk"
        case .deepVoice: return "Deep voice"
        case .robot: return "Robot"
        case .alien: return "Alien"
        case .monster: return "Monster"
        }
    }

    /// One line for menus and search.
    public var summary: String {
        switch self {
        case .behindWall: return "Dull and quiet, as if heard through a wall."
        case .nextRoom: return "Softer and roomier, from the room next door."
        case .underwater: return "Deep muffle with a slow wobble and bubbles."
        case .muffled: return "Strongly muffled, like covered ears."
        case .earRinging: return "Muffled with a high ringing, like after a flashbang; fades back from the playhead."
        case .phoneCall: return "Thin, narrow and a little crunchy."
        case .walkieTalkie: return "Narrow and distorted, with hiss and a squelch at the end."
        case .megaphone: return "Loud, honky and distorted with a short slap."
        case .carRadio: return "Boomy little speakers in a car."
        case .smallSpeaker: return "From a phone or laptop speaker in the room."
        case .farAway: return "Quieter, duller and further back in a big space."
        case .helmet: return "Boxy and close, inside a helmet or mask."
        case .smallRoom: return "A short, close room."
        case .bigHall: return "A long, wide hall."
        case .cave: return "Dark tail and echoes off the rock."
        case .stadium: return "Huge space with echoes from the stands."
        case .slowed: return "A little lower with a soft, wide tail."
        case .chipmunk: return "Pitched way up."
        case .deepVoice: return "Pitched down with more body."
        case .robot: return "Metallic ring-modulated voice."
        case .alien: return "Warbling, ringing and a little higher."
        case .monster: return "Very low, rough and big."
        }
    }

    /// An SF Symbol name.
    public var symbol: String {
        switch self {
        case .behindWall: return "square.split.2x1"
        case .nextRoom: return "door.left.hand.open"
        case .underwater: return "drop"
        case .muffled: return "ear.trianglebadge.exclamationmark"
        case .earRinging: return "burst"
        case .phoneCall: return "phone"
        case .walkieTalkie: return "antenna.radiowaves.left.and.right"
        case .megaphone: return "megaphone"
        case .carRadio: return "car"
        case .smallSpeaker: return "hifispeaker"
        case .farAway: return "mountain.2"
        case .helmet: return "theatermasks"
        case .smallRoom: return "square"
        case .bigHall: return "building.columns"
        case .cave: return "circle.bottomhalf.filled"
        case .stadium: return "sportscourt"
        case .slowed: return "moon.zzz"
        case .chipmunk: return "hare"
        case .deepVoice: return "tortoise"
        case .robot: return "cpu"
        case .alien: return "sparkles"
        case .monster: return "flame"
        }
    }

    /// How `amount` goes from where the mood is put, for moods that come and go by themselves (the ringing after a
    /// blast holds for half a second and wears off over four); empty: it stays as set.
    public var fade: [EffectPreset.Key] {
        switch self {
        case .earRinging:
            return [EffectPreset.Key(.zero, 1, .hold), EffectPreset.Key(Time(seconds: 0.5), 1, .easeInOut),
                    EffectPreset.Key(Time(seconds: 4.5), 0)]
        default:
            return []
        }
    }

    public var recipe: SoundMoodRecipe { SoundMoodRecipe.of(self) }
}

/// What a mood is made of, at `amount` 1 with `tone` 0, `space` 1 and `character` 1. Blocks run in this order: pitch,
/// noise (hiss, squelch), high passes, low passes, bells and shelves, comb, ring modulation, wobble, tremolo,
/// distortion, gain, bubbles, then the room (reverb, echo) and the ringing tone.
public struct SoundMoodRecipe: Sendable {
    public struct Bell: Sendable {
        public var frequency: Double, q: Double, gain: Double
        public init(_ frequency: Double, q: Double, _ gain: Double) { self.frequency = frequency; self.q = q; self.gain = gain }
    }

    /// Semitones (character scales it).
    public var pitch = 0.0
    /// Cascaded 12 dB/octave high passes (Hz) and their resonance.
    public var highPass: [Double] = []
    public var highPassQ = 0.7071
    /// Cascaded low passes (Hz); the first has `lowPassQ`, the others are flat.
    public var lowPass: [Double] = []
    public var lowPassQ = 0.7071
    public var bells: [Bell] = []
    /// Shelves: frequency (Hz) and gain (dB); nil when not used.
    public var lowShelf: (frequency: Double, gain: Double)? {
        get { lowShelfFrequency.map { ($0, lowShelfGain) } }
        set { lowShelfFrequency = newValue?.frequency; lowShelfGain = newValue?.gain ?? 0 }
    }
    public var lowShelfFrequency: Double?
    public var lowShelfGain = 0.0
    /// A short resonant comb: delay (ms) and feedback (helmets, robots).
    public var combMs = 0.0, combFeedback = 0.0
    /// Ring modulation: carrier (Hz) and depth 0…1.
    public var ringFrequency = 0.0, ringDepth = 0.0
    /// A wobble (a moving delay, so the pitch sways): rate (Hz) and depth (ms).
    public var wobbleRate = 0.0, wobbleDepthMs = 0.0
    /// Tremolo: rate (Hz) and depth 0…1.
    public var tremoloRate = 0.0, tremoloDepth = 0.0
    /// Soft-clip drive (0 clean).
    public var drive = 0.0
    /// Level change, dB.
    public var gain = 0.0
    /// Hiss (dB below full scale; nil none) while there is sound, and the squelch when it stops.
    public var hiss: Double?
    public var squelch = false
    /// Bubbles a second.
    public var bubbles = 0.0
    /// Reverb: wet level, size 0…1, damping 0…1 and pre-delay (ms). No reverb when `reverbMix` is 0.
    public var reverbMix = 0.0, reverbSize = 0.5, reverbDamping = 0.5, preDelayMs = 0.0
    /// Echo: time (ms), feedback, wet level.
    public var echoMs = 0.0, echoFeedback = 0.0, echoMix = 0.0
    /// The level of the sound itself next to the room (far away: mostly room).
    public var dry = 1.0
    /// The ringing tone: frequency (Hz) and level (dB); nil none.
    public var ringTone: (frequency: Double, level: Double)? {
        get { ringToneFrequency.map { ($0, ringToneLevel) } }
        set { ringToneFrequency = newValue?.frequency; ringToneLevel = newValue?.level ?? 0 }
    }
    public var ringToneFrequency: Double?
    public var ringToneLevel = 0.0

    public init() {}

    static func of(_ mood: SoundMood) -> SoundMoodRecipe {
        var r = SoundMoodRecipe()
        switch mood {
        case .behindWall:
            // Walls let the lows through: a gentle double low pass, a little low-mid boom, a dark little room.
            r.lowPass = [650, 1800]; r.lowPassQ = 0.55
            r.bells = [Bell(180, q: 1, 4)]
            r.reverbMix = 0.12; r.reverbSize = 0.3; r.reverbDamping = 0.7; r.preDelayMs = 8
            r.gain = -6
        case .nextRoom:
            r.lowPass = [1100, 3000]; r.lowPassQ = 0.6
            r.bells = [Bell(250, q: 1, 2)]
            r.reverbMix = 0.25; r.reverbSize = 0.5; r.reverbDamping = 0.6; r.preDelayMs = 12; r.dry = 0.8
            r.gain = -4
        case .underwater:
            // A resonant low pass (the "boomy" water), a slow pitch sway and level wobble, bubbles.
            r.lowPass = [420, 1000]; r.lowPassQ = 1.4
            r.bells = [Bell(250, q: 1.2, 4)]
            r.wobbleRate = 0.7; r.wobbleDepthMs = 3
            r.tremoloRate = 2.5; r.tremoloDepth = 0.15
            r.bubbles = 3
            r.reverbMix = 0.18; r.reverbSize = 0.45; r.reverbDamping = 0.8
            r.gain = -3
        case .muffled:
            r.lowPass = [450, 900]; r.lowPassQ = 0.6
            r.lowShelf = (150, 3)
            r.gain = -6
        case .earRinging:
            r.lowPass = [350, 800]; r.lowPassQ = 0.6
            r.lowShelf = (150, 2)
            r.gain = -9
            r.ringTone = (3600, -16)
        case .phoneCall:
            r.highPass = [320, 320]; r.lowPass = [3400, 3400]
            r.bells = [Bell(1500, q: 1, 4)]
            r.drive = 1.8; r.gain = -2
        case .walkieTalkie:
            r.highPass = [500, 500]; r.lowPass = [2700, 2700]
            r.bells = [Bell(1800, q: 1.2, 6)]
            r.drive = 5; r.gain = -4
            r.hiss = -34; r.squelch = true
        case .megaphone:
            r.highPass = [550, 550]; r.lowPass = [4200, 6000]
            r.bells = [Bell(2000, q: 1.4, 8)]
            r.drive = 3.5; r.gain = -2
            r.echoMs = 120; r.echoFeedback = 0.15; r.echoMix = 0.12
        case .carRadio:
            r.highPass = [110]; r.lowPass = [6000, 9000]
            r.bells = [Bell(120, q: 1.2, 5), Bell(2500, q: 1, -3)]
            r.drive = 1.5; r.gain = -2
            r.reverbMix = 0.08; r.reverbSize = 0.15; r.reverbDamping = 0.7; r.preDelayMs = 2
        case .smallSpeaker:
            r.highPass = [650]; r.highPassQ = 1.3; r.lowPass = [7500]
            r.bells = [Bell(2500, q: 1.2, 4)]
            r.drive = 1.3; r.gain = -3
        case .farAway:
            // Air takes the highs, the lows don't carry; mostly the room is heard, after a gap.
            r.highPass = [180]; r.lowPass = [2200]; r.lowPassQ = 0.6
            r.reverbMix = 0.5; r.reverbSize = 0.7; r.reverbDamping = 0.6; r.preDelayMs = 60; r.dry = 0.35
            r.gain = -8
        case .helmet:
            r.highPass = [120]; r.lowPass = [5000]
            r.bells = [Bell(500, q: 2, 6), Bell(1200, q: 3, 3)]
            r.combMs = 1.6; r.combFeedback = 0.45
            r.reverbMix = 0.08; r.reverbSize = 0.1; r.reverbDamping = 0.3
            r.gain = -2
        case .smallRoom:
            r.reverbMix = 0.3; r.reverbSize = 0.35; r.reverbDamping = 0.5; r.preDelayMs = 4; r.dry = 0.9
        case .bigHall:
            r.reverbMix = 0.4; r.reverbSize = 0.85; r.reverbDamping = 0.35; r.preDelayMs = 25; r.dry = 0.85
        case .cave:
            r.reverbMix = 0.45; r.reverbSize = 0.95; r.reverbDamping = 0.5; r.preDelayMs = 40; r.dry = 0.8
            r.echoMs = 320; r.echoFeedback = 0.35; r.echoMix = 0.25
        case .stadium:
            r.reverbMix = 0.3; r.reverbSize = 0.9; r.reverbDamping = 0.4; r.preDelayMs = 30; r.dry = 0.85
            r.echoMs = 220; r.echoFeedback = 0.25; r.echoMix = 0.2
        case .slowed:
            r.pitch = -3; r.lowPass = [7000]
            r.reverbMix = 0.35; r.reverbSize = 0.8; r.reverbDamping = 0.5; r.preDelayMs = 20; r.dry = 0.9
        case .chipmunk:
            r.pitch = 7; r.highPass = [150]
        case .deepVoice:
            r.pitch = -6; r.lowShelf = (200, 3)
        case .robot:
            r.highPass = [100]
            r.ringFrequency = 70; r.ringDepth = 0.8
            r.combMs = 5; r.combFeedback = 0.55
            r.drive = 1.2; r.gain = 3
        case .alien:
            r.pitch = 3
            r.ringFrequency = 450; r.ringDepth = 0.5
            r.wobbleRate = 5; r.wobbleDepthMs = 1.2; r.gain = 3
            r.reverbMix = 0.2; r.reverbSize = 0.5; r.reverbDamping = 0.5; r.preDelayMs = 10
        case .monster:
            r.pitch = -8; r.lowShelf = (150, 5)
            r.drive = 2.5; r.gain = -4
            r.reverbMix = 0.15; r.reverbSize = 0.6; r.reverbDamping = 0.7; r.preDelayMs = 5
        }
        return r
    }
}

// MARK: The model

extension AudioEffect {
    /// A sound mood effect at its defaults (`amount` 1).
    public init(id: UUID = UUID(), mood: SoundMood) {
        self.init(id: id, kind: .mood)
        self.mood = mood
    }

    /// The name to show: the mood's for a sound mood, else the kind's.
    public var title: String { kind == .mood ? (mood ?? .behindWall).title : kind.title }
}

extension Project {
    /// Adds a sound mood after the clip's other audio effects. A mood that comes and goes by itself (`fade`, the
    /// ringing after a blast) gets its `amount` keyframes from `time` (a timeline time; outside the clip counts as
    /// its nearest end; keyframes past the clip's end are left out, the last kept at the end); without a time it
    /// stays at 1. Only for clips with sound.
    @discardableResult
    public mutating func addSoundMood(_ mood: SoundMood, to clipID: UUID, at time: Time? = nil) throws -> AudioEffect {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard playsOwnSound(tracks[at.track].clips[at.clip]) else { throw EditError.noSound }
        var effect = AudioEffect(mood: mood)
        let clip = tracks[at.track].clips[at.clip]
        if let time, !mood.fade.isEmpty, let p = AudioEffectKind.mood.parameter("amount") {
            let rate = settings.frameRate
            let start = rate.snap(time).clamped(clip.start, clip.end)
            let tolerance = Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed)
            var list: [Keyframe] = []
            for k in mood.fade.sorted(by: { $0.offset < $1.offset }) {
                let t = rate.snap(start + max(.zero, k.offset))
                list.set(at: clip.sourceTime(at: min(t, clip.end)), value: p.clamp(k.value), easing: k.easing.normalized,
                         tolerance: tolerance)
                if t >= clip.end { break }
            }
            if !list.isEmpty { effect.parameters["amount"] = Animatable(value: list[0].value, keyframes: list) }
        }
        tracks[at.track].clips[at.clip].audioEffects.append(effect)
        return effect
    }

    /// Changes which mood a sound mood effect is (its settings stay). Only for effects of kind `.mood`.
    public mutating func setSoundMood(_ mood: SoundMood, of effectID: UUID, in clipID: UUID) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        guard tracks[at.track].clips[at.clip].audioEffects[at.effect].kind == .mood else { throw EditError.outOfRange }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].mood = mood
    }
}

// MARK: Running a mood

/// One sound mood with its memory, ready to run on planar sound in place (the engine's tap; tests and other ports
/// call it directly). Never allocates after `init`.
///
/// How `amount` works, so it can be keyframed without clicks: it is smoothed over about 15 ms, and every block
/// follows it: filters glide from wide open (20 Hz, 20 kHz) to their place on a log scale, bells, gain, pitch,
/// distortion, modulation, noise and the room grow with it, the ringing tone with its square (so it dies away
/// sooner than the muffle). Below 0.25 the result also crossfades to the sound itself, and at 0 the sound is passed
/// on untouched (bit for bit) and the blocks are cleared.
public final class SoundMoodProcessor {
    public let mood: SoundMood
    public let recipe: SoundMoodRecipe
    public let sampleRate: Double
    public let channels: Int
    /// How often the filters are worked out again while settings move, in samples.
    public static let controlStep = 16
    /// Below this amount the mood also crossfades to the sound itself.
    public static let blend = 0.25

    private var target = (amount: 0.0, tone: 0.0, space: 1.0, character: 1.0)
    private var now = (amount: 0.0, tone: 0.0, space: 1.0, character: 1.0)
    private var configured = false
    private let glide: Double
    private var idle = true
    private var countdown = 0
    private var computed = (amount: Double.nan, tone: Double.nan, character: Double.nan)

    // Filters: every section's coefficients and per-channel memory.
    private let sectionCount: Int
    private var sections: [BiquadSection]
    private let memory: UnsafeMutablePointer<BiquadMemory>

    private var shifter: MoodPitchShifter?
    private var comb: MoodDelayLine?
    private var ring: RingModulator
    private var wobble: SineOscillator
    private var wobbleLine: MoodDelayLine?
    private var tremolo: SineOscillator
    private var noise = NoiseSource()
    private var squelch: Squelch
    private var bubbles: BubbleGenerator
    private var bubbleGate: EnvelopeFollower
    private var reverb: MoodReverb?
    private var echo: MoodDelayLine?
    private var tone: ToneGenerator
    private let frame: UnsafeMutablePointer<Double>
    private let wet: UnsafeMutablePointer<Double>
    private let dryFrame: UnsafeMutablePointer<Double>
    private let room: UnsafeMutablePointer<Double>

    public init(mood: SoundMood, sampleRate: Double, channels: Int) {
        self.mood = mood
        recipe = mood.recipe
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000
        self.channels = max(1, channels)
        let sr = self.sampleRate, n = self.channels
        glide = 1 - exp(-1 / (0.015 * sr))
        sectionCount = recipe.highPass.count + recipe.lowPass.count + recipe.bells.count
            + (recipe.lowShelfFrequency == nil ? 0 : 1)
        sections = Array(repeating: .identity, count: sectionCount)
        memory = .allocate(capacity: max(1, sectionCount * n))
        memory.initialize(repeating: BiquadMemory(), count: max(1, sectionCount * n))
        if recipe.pitch != 0 { shifter = MoodPitchShifter(channels: n, sampleRate: sr) }
        if recipe.combMs > 0 { comb = MoodDelayLine(channels: n, maxSeconds: recipe.combMs / 1000 + 0.01, sampleRate: sr) }
        ring = RingModulator(frequency: recipe.ringFrequency, sampleRate: sr)
        wobble = SineOscillator(frequency: recipe.wobbleRate, sampleRate: sr, phase: 0.75)
        if recipe.wobbleDepthMs > 0 {
            wobbleLine = MoodDelayLine(channels: n, maxSeconds: recipe.wobbleDepthMs * 2.2 / 1000 + 0.01, sampleRate: sr)
        }
        tremolo = SineOscillator(frequency: recipe.tremoloRate, sampleRate: sr)
        squelch = Squelch(sampleRate: sr)
        bubbles = BubbleGenerator(sampleRate: sr)
        bubbleGate = EnvelopeFollower(attack: 0.01, release: 0.6, sampleRate: sr)
        if recipe.reverbMix > 0 {
            let r = MoodReverb(channels: n, sampleRate: sr)
            r.set(size: recipe.reverbSize, damping: recipe.reverbDamping, preDelayMs: recipe.preDelayMs)
            reverb = r
        }
        if recipe.echoMs > 0 { echo = MoodDelayLine(channels: n, maxSeconds: recipe.echoMs / 1000 + 0.01, sampleRate: sr) }
        tone = ToneGenerator(frequency: recipe.ringToneFrequency ?? 1000, sampleRate: sr, attack: 0.02, release: 0.05)
        frame = .allocate(capacity: n); frame.initialize(repeating: 0, count: n)
        wet = .allocate(capacity: n); wet.initialize(repeating: 0, count: n)
        dryFrame = .allocate(capacity: n); dryFrame.initialize(repeating: 0, count: n)
        room = .allocate(capacity: n); room.initialize(repeating: 0, count: n)
        bubbles.reset()
    }

    deinit {
        memory.deallocate()
        frame.deallocate(); wet.deallocate(); dryFrame.deallocate(); room.deallocate()
    }

    /// The settings: amount 0…1, tone −1…1, space 0…2, character 0…2 (kept in range). The first call sets them at
    /// once; later ones are glided to.
    public func set(amount: Double, tone: Double, space: Double, character: Double) {
        func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ d: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : d }
        target = (clamp(amount, 0, 1, 0), clamp(tone, -1, 1, 0), clamp(space, 0, 2, 1), clamp(character, 0, 2, 1))
        if !configured { now = target; configured = true }
    }

    /// Forgets the sound so far (a seek), and jumps to the settings.
    public func reset() {
        clear()
        shifter?.reset(); echo?.reset()
        now = target
    }

    private func clear() {
        memory.update(repeating: BiquadMemory(), count: max(1, sectionCount * channels))
        comb?.reset(); wobbleLine?.reset(); reverb?.reset()
        ring.carrier.reset(); wobble.reset(phase: 0.75); tremolo.reset()
        noise.reset(); squelch.reset(); bubbles.reset(); bubbleGate.reset(); tone.reset()
        computed = (.nan, .nan, .nan)
        countdown = 0
        idle = true
    }

    /// Works the filters out for the settings now.
    private func computeSections() {
        let d = now.amount, t = now.tone, k = now.character
        computed = (d, t, k)
        let shift = pow(2, t), sr = sampleRate
        var s = 0
        for f in recipe.highPass {
            let target = f * shift
            let q = 0.7071 + (recipe.highPassQ - 0.7071) * d
            sections[s] = .highPass(frequency: 20 * pow(target / 20, d), q: q, sampleRate: sr); s += 1
        }
        for (i, f) in recipe.lowPass.enumerated() {
            let open = min(16_000, sr / 3), target = min(f * shift, open)
            let q = i == 0 ? 0.7071 + (recipe.lowPassQ - 0.7071) * d : 0.7071
            sections[s] = MoodFilters.lowPass(frequency: open * pow(target / open, d), q: q, sampleRate: sr); s += 1
        }
        for b in recipe.bells {
            sections[s] = MoodFilters.peak(frequency: b.frequency, q: b.q, gain: b.gain * d * min(k, 1.5), sampleRate: sr)
            s += 1
        }
        if let f = recipe.lowShelfFrequency {
            sections[s] = MoodFilters.lowShelf(frequency: f, gain: recipe.lowShelfGain * d, sampleRate: sr); s += 1
        }
    }

    /// In place, planar; `count` channels of `frames` samples.
    public func process(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let n = min(count, channels)
        guard n > 0, frames > 0 else { return }
        if idle && target.amount == 0 && now.amount == 0 {
            // Off: untouched, and the tone, space and character settle at once. The pitch shifter and the echo keep
            // listening, so turning the mood on later doesn't start from silence (or bring a sudden echo).
            now = target
            if shifter != nil || echo != nil {
                let fb = min(recipe.echoFeedback * now.space, 0.9), delay = recipe.echoMs / 1000 * sampleRate
                for i in 0..<frames {
                    for c in 0..<n { frame[c] = Double(data[c][i]) }
                    shifter?.prime(frame, count: n)
                    if let echo {
                        for c in 0..<n { echo.put(c, frame[c] + echo.read(c, delay: delay) * fb) }
                        echo.advance()
                    }
                }
            }
            return
        }
        idle = false
        let r = recipe, sr = sampleRate
        for i in 0..<frames {
            // Settings, smoothed every sample.
            now.amount += (target.amount - now.amount) * glide
            now.tone += (target.tone - now.tone) * glide
            now.space += (target.space - now.space) * glide
            now.character += (target.character - now.character) * glide
            if abs(now.amount - target.amount) < 1e-6 { now.amount = target.amount }
            let d = now.amount, k = now.character, sp = now.space
            if countdown <= 0 {
                if d != computed.amount || now.tone != computed.tone || k != computed.character { computeSections() }
                countdown = Self.controlStep
            }
            countdown -= 1

            for c in 0..<n { dryFrame[c] = Double(data[c][i]); frame[c] = dryFrame[c] }

            // Pitch.
            if let shifter {
                let semis = min(max(r.pitch * k, -12), 12) * d
                shifter.run(frame, count: n, ratio: pow(2, semis / 12))
            }
            // Hiss while there is sound, and the squelch when it stops (filtered with the sound, below).
            if let hiss = r.hiss {
                var mono = 0.0
                for c in 0..<n { mono += dryFrame[c] }
                let s = squelch.run(mono / Double(n))
                let level = pow(10, hiss / 20) * d * k
                let burst = r.squelch ? s.burst * 0.25 * d * min(k, 1.5) : 0
                let add = noise.next() * (level * s.open + burst)
                for c in 0..<n { frame[c] += add }
            }
            // Filters.
            if sectionCount > 0 {
                for c in 0..<n {
                    var x = frame[c]
                    let base = c * sectionCount
                    for s in 0..<sectionCount { x = memory[base + s].run(x, sections[s]) }
                    frame[c] = x
                }
            }
            // Comb: a short resonance (helmet, robot).
            if let comb {
                let g = min(r.combFeedback * min(k, 1.6), 0.9) * d
                let delay = r.combMs / 1000 * sr
                for c in 0..<n {
                    let y = frame[c] + g * comb.read(c, delay: delay)
                    comb.put(c, y)
                    frame[c] = y * (1 - 0.5 * g)
                }
                comb.advance()
            }
            // Ring modulation.
            if r.ringDepth > 0 {
                let g = ring.gain(depth: min(r.ringDepth * k, 1) * d)
                for c in 0..<n { frame[c] *= g }
            }
            // Wobble: a delay that sways, so the pitch does.
            if let line = wobbleLine {
                let depth = r.wobbleDepthMs / 1000 * sr * min(k, 2) * d
                let delay = 1 + depth * (1 + wobble.next())
                for c in 0..<n { line.put(c, frame[c]) }
                line.advance()
                for c in 0..<n { frame[c] = line.read(c, delay: delay) }
            }
            // Tremolo.
            if r.tremoloDepth > 0 {
                let depth = min(r.tremoloDepth * k, 0.9) * d
                let g = 1 - depth * 0.5 * (1 + tremolo.next())
                for c in 0..<n { frame[c] *= g }
            }
            // Distortion, mixed in with the amount. Soft clipping brings quiet sound up by drive / tanh(drive);
            // half of that (in dB) is taken back, so a crunchy mood isn't much louder.
            if r.drive > 0 {
                let drive = r.drive * k
                let makeup = drive > 1e-3 ? 1 / sqrt(drive / tanh(drive)) : 1
                for c in 0..<n {
                    frame[c] += (SoftClip.shape(frame[c], drive: drive) * makeup - frame[c]) * d
                }
            }
            // Level.
            if r.gain != 0 {
                let g = pow(10, r.gain * d / 20)
                for c in 0..<n { frame[c] *= g }
            }
            // Bubbles while there is sound.
            if r.bubbles > 0 {
                var mono = 0.0
                for c in 0..<n { mono += dryFrame[c] }
                let gate = min(bubbleGate.run(mono / Double(n)) * 20, 1)
                let b = bubbles.next(rate: r.bubbles * k) * 0.1 * d * gate
                for c in 0..<n { frame[c] += b }
            }
            // The room: reverb and echo fed by the sound so far; the sound itself turned down for far moods.
            if reverb != nil || echo != nil {
                let dry = 1 + (r.dry - 1) * d
                for c in 0..<n { wet[c] = 0 }
                if let reverb {
                    reverb.run(UnsafePointer(frame), room, count: n)
                    let g = r.reverbMix * sp * d
                    for c in 0..<n { wet[c] += room[c] * g }
                }
                if let echo {
                    let delay = r.echoMs / 1000 * sr
                    let g = r.echoMix * sp * d, fb = min(r.echoFeedback * sp, 0.9)
                    for c in 0..<n {
                        let e = echo.read(c, delay: delay)
                        echo.put(c, frame[c] + e * fb)
                        wet[c] += e * g
                    }
                    echo.advance()
                }
                for c in 0..<n { frame[c] = frame[c] * dry + wet[c] }
            }
            // The ringing in the ears: not muffled, and fading with the square of the amount.
            if let level = r.ringToneFrequency.map({ _ in pow(10, r.ringToneLevel / 20) }) {
                let s = tone.next(level: level * k * d * d)
                for c in 0..<n { frame[c] += s }
            }
            // Below 0.1, crossfade to the sound itself; at 0 it is the sound itself.
            let w = d >= Self.blend ? 1 : smooth(d / Self.blend)
            for c in 0..<n {
                let x = dryFrame[c]
                var y = w == 1 ? frame[c] : x + (frame[c] - x) * w
                if !y.isFinite { y = 0 }
                data[c][i] = Float(y)
            }
        }
        if target.amount == 0 && now.amount == 0 { clear() }
    }

    @inline(__always) private func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }
}
