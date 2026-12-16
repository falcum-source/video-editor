import Foundation

/// The kinds of effect on a clip's sound. Each one's settings are `parameters` (units "dB", "Hz", "ms", "st" for
/// semitones, or "" for a plain number).
public enum AudioEffectKind: String, Codable, CaseIterable, Sendable {
    case equalizer, highPass, lowPass, compressor, noiseGate, reverb, delay, pitch, voiceEnhance
    /// Noise reduction (SpectralDenoise.swift), de-esser and hum removal (DeEssHum.swift).
    case denoise, deEss, deHum
    /// A peak limiter with no delay (MixRouting.swift, `PeakLimiter`), mostly for the master and submixes.
    case limiter
    /// A sound mood (SoundMoods.swift): behind a wall, underwater, walkie-talkie, robot… which one is the effect's
    /// `mood`; one `amount` plus tone, space and character.
    case mood
    /// "Enhance voice" (VoiceEnhance.swift): a one-click clean-up chain for speech, one `strength`; the microphone
    /// it is tuned for is the effect's `voiceMic`.
    case enhanceVoice
    /// Stereo width (mid/side): the side signal (what differs between left and right) times `width`; 0 is mono, 1
    /// the sound as it is, 2 twice as wide. Does nothing to a mono sound.
    case stereoWidth

    public var title: String {
        switch self {
        case .equalizer: return "Equalizer"
        case .highPass: return "High pass"
        case .lowPass: return "Low pass"
        case .compressor: return "Compressor"
        case .noiseGate: return "Noise gate"
        case .reverb: return "Reverb"
        case .delay: return "Echo"
        case .pitch: return "Pitch"
        case .voiceEnhance: return "Voice enhance"
        case .denoise: return "Noise reduction"
        case .deEss: return "De-esser"
        case .deHum: return "Hum removal"
        case .limiter: return "Limiter"
        case .mood: return "Sound mood"
        case .enhanceVoice: return "Enhance voice"
        case .stereoWidth: return "Stereo width"
        }
    }

    public var parameters: [EffectParameter] {
        typealias P = EffectParameter
        switch self {
        case .equalizer:
            // Low shelf at 120 Hz, a bell at `midFrequency`, high shelf at 8 kHz.
            return [P(key: "low", title: "Low", range: -24...24, defaultValue: 0, unit: "dB"),
                    P(key: "mid", title: "Mid", range: -24...24, defaultValue: 0, unit: "dB"),
                    P(key: "midFrequency", title: "Mid frequency", range: 200...5000, defaultValue: 1000, unit: "Hz"),
                    P(key: "high", title: "High", range: -24...24, defaultValue: 0, unit: "dB")]
        case .highPass:
            // Resonance is the filter's Q: 0.7071 flat, higher rings at the cutoff.
            return [P(key: "frequency", title: "Frequency", range: 20...2000, defaultValue: 80, unit: "Hz"),
                    P(key: "resonance", title: "Resonance", range: 0.5...10, defaultValue: 0.7071)]
        case .lowPass:
            return [P(key: "frequency", title: "Cutoff", range: 50...20000, defaultValue: 8000, unit: "Hz"),
                    P(key: "resonance", title: "Resonance", range: 0.5...10, defaultValue: 0.7071)]
        case .compressor:
            return [P(key: "threshold", title: "Threshold", range: -60...0, defaultValue: -18, unit: "dB"),
                    P(key: "ratio", title: "Ratio", range: 1...20, defaultValue: 4),
                    P(key: "attack", title: "Attack", range: 0.1...200, defaultValue: 10, unit: "ms"),
                    P(key: "release", title: "Release", range: 10...2000, defaultValue: 150, unit: "ms"),
                    P(key: "makeup", title: "Makeup gain", range: 0...24, defaultValue: 0, unit: "dB")]
        case .noiseGate:
            return [P(key: "threshold", title: "Threshold", range: -90...0, defaultValue: -50, unit: "dB")]
        case .reverb:
            return [P(key: "mix", title: "Mix", range: 0...1, defaultValue: 0.3),
                    P(key: "size", title: "Room size", range: 0...1, defaultValue: 0.5)]
        case .delay:
            return [P(key: "time", title: "Time", range: 1...2000, defaultValue: 250, unit: "ms"),
                    P(key: "feedback", title: "Feedback", range: 0...0.95, defaultValue: 0.35),
                    P(key: "mix", title: "Mix", range: 0...1, defaultValue: 0.3)]
        case .pitch:
            return [P(key: "semitones", title: "Pitch", range: -12...12, defaultValue: 0, unit: "st")]
        case .voiceEnhance:
            // One knob: a high pass, less mud, more presence and gentle compression, all growing with it.
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 0.5)]
        case .denoise:
            // How far the noise comes down: 0 nothing, 1 up to 30 dB. The noise is the effect's learned
            // `noiseProfile`, or else followed through the quiet moments as it plays.
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 0.6)]
        case .deEss:
            return [P(key: "frequency", title: "Frequency", range: 2000...12000, defaultValue: 6000, unit: "Hz"),
                    P(key: "threshold", title: "Threshold", range: -60...0, defaultValue: -30, unit: "dB"),
                    P(key: "range", title: "Reduction", range: 0...24, defaultValue: 8, unit: "dB")]
        case .deHum:
            return [P(key: "frequency", title: "Frequency", range: 45...65, defaultValue: 50, unit: "Hz"),
                    P(key: "harmonics", title: "Harmonics", range: 1...8, defaultValue: 4),
                    P(key: "amount", title: "Amount", range: 0...1, defaultValue: 1)]
        case .limiter:
            return [P(key: "gain", title: "Input gain", range: 0...24, defaultValue: 0, unit: "dB"),
                    P(key: "ceiling", title: "Ceiling", range: -24...0, defaultValue: -1, unit: "dB"),
                    P(key: "release", title: "Release", range: 10...1000, defaultValue: 100, unit: "ms")]
        case .mood:
            // One amount for the whole mood (keyframe it to fade the mood in and out), then the advanced three.
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 1),
                    P(key: "tone", title: "Tone", range: -1...1, defaultValue: 0),
                    P(key: "space", title: "Space", range: 0...2, defaultValue: 1),
                    P(key: "character", title: "Character", range: 0...2, defaultValue: 1)]
        case .enhanceVoice:
            // 0 the sound untouched, 1 the whole clean-up (hum, rumble, noise, room, EQ, de-ess, level, peaks).
            return [P(key: "strength", title: "Strength", range: 0...1, defaultValue: VoiceEnhancer.defaultStrength)]
        case .stereoWidth:
            return [P(key: "width", title: "Width", range: 0...2, defaultValue: 1)]
        }
    }

    public func parameter(_ key: String) -> EffectParameter? { parameters.first { $0.key == key } }
}

/// An effect on a clip's sound. A clip's audio effects run in order.
public struct AudioEffect: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: AudioEffectKind
    public var enabled: Bool
    /// Every key of `kind.parameters`, nothing else.
    public var parameters: [String: Animatable]
    /// For `.denoise` and `.enhanceVoice`: the noise learned from the clip (`Project.setNoiseProfile`); nil:
    /// followed as it plays.
    public var noiseProfile: NoiseProfile? = nil
    /// For `.mood`: which sound mood (always set for that kind, nil for the others).
    public var mood: SoundMood? = nil
    /// For `.enhanceVoice`: the microphone it is tuned for (always set for that kind, nil for the others).
    public var voiceMic: VoiceMic? = nil

    /// All settings at their defaults (a `.mood` is "Behind a wall", `init(mood:)` picks one; an `.enhanceVoice`
    /// is for a `.general` mic, `init(voiceMic:strength:)` picks one).
    public init(id: UUID = UUID(), kind: AudioEffectKind) {
        self.id = id; self.kind = kind; enabled = true
        if kind == .mood { mood = .behindWall }
        if kind == .enhanceVoice { voiceMic = .general }
        parameters = Dictionary(uniqueKeysWithValues: kind.parameters.map { ($0.key, Animatable(value: $0.defaultValue)) })
    }

    /// A setting at a SOURCE time (`clip.sourceTime(at:)`), inside its range; the default when missing.
    public func value(_ key: String, at sourceTime: Time) -> Double {
        guard let p = kind.parameter(key) else { return 0 }
        guard let v = parameters[key]?.value(at: sourceTime), v.isFinite else { return p.defaultValue }
        return p.clamp(v)
    }

    private enum CodingKeys: String, CodingKey { case id, kind, enabled, parameters, noiseProfile, mood, voiceMic }

    // A setting added to an effect later opens at its default; one no longer used is dropped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(AudioEffectKind.self, forKey: .kind)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        let saved = try c.decodeIfPresent([String: Animatable].self, forKey: .parameters) ?? [:]
        parameters = Dictionary(uniqueKeysWithValues: kind.parameters.map { ($0.key, saved[$0.key] ?? Animatable(value: $0.defaultValue)) })
        noiseProfile = try c.decodeIfPresent(NoiseProfile.self, forKey: .noiseProfile)
        // A mood this version doesn't know opens as the first one.
        mood = kind == .mood ? ((try? c.decodeIfPresent(SoundMood.self, forKey: .mood)) ?? .behindWall) : nil
        // The same for a microphone this version doesn't know (or none): general.
        voiceMic = kind == .enhanceVoice ? ((try? c.decodeIfPresent(VoiceMic.self, forKey: .voiceMic)) ?? .general) : nil
    }
}

extension Project {
    /// Whether a clip has sound that audio effects can work on: a sound file, or a video file with sound (on
    /// either kind of track). Pictures, titles and silent videos have none.
    public func hasSound(_ clip: Clip) -> Bool {
        Self.hasSound(clip, media: mediaItem(clip.mediaID))
    }

    static func hasSound(_ clip: Clip, media item: MediaItem?) -> Bool {
        guard let item, !clip.freeze else { return false }   // a still is silent
        return item.kind == .audio || ((item.kind == .video || item.kind == .sequence) && item.hasAudio)
    }

    func locatedAudioEffect(_ effectID: UUID, in clipID: UUID) throws -> (track: Int, clip: Int, effect: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard let e = tracks[at.track].clips[at.clip].audioEffects.firstIndex(where: { $0.id == effectID }) else {
            throw EditError.noSuchEffect
        }
        return (at.track, at.clip, e)
    }

    // MARK: Audio effects

    /// Adds an audio effect at its defaults after the clip's other audio effects. Only for clips with sound.
    @discardableResult
    public mutating func addAudioEffect(_ kind: AudioEffectKind, to clipID: UUID) throws -> AudioEffect {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        // A picture whose sound is a linked clip: the effect goes on that sound clip, not here.
        guard playsOwnSound(tracks[at.track].clips[at.clip]) else { throw EditError.noSound }
        let effect = AudioEffect(kind: kind)
        tracks[at.track].clips[at.clip].audioEffects.append(effect)
        return effect
    }

    public mutating func removeAudioEffect(_ effectID: UUID, from clipID: UUID) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        tracks[at.track].clips[at.clip].audioEffects.remove(at: at.effect)
    }

    /// Puts an audio effect at another place in the clip's order (kept inside the list).
    public mutating func moveAudioEffect(_ effectID: UUID, in clipID: UUID, to index: Int) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        var effects = tracks[at.track].clips[at.clip].audioEffects
        let effect = effects.remove(at: at.effect)
        effects.insert(effect, at: min(max(index, 0), effects.count))
        tracks[at.track].clips[at.clip].audioEffects = effects
    }

    public mutating func setAudioEffectEnabled(_ effectID: UUID, in clipID: UUID, _ enabled: Bool) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        tracks[at.track].clips[at.clip].audioEffects[at.effect].enabled = enabled
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    public mutating func setAudioEffectParameter(_ key: String, of effectID: UUID, in clipID: UUID, to value: Double,
                                                 at time: Time?) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard let parameter = clip.audioEffects[at.effect].kind.parameter(key), value.isFinite else {
            throw EditError.outOfRange
        }
        let v = parameter.clamp(value)
        var animatable = clip.audioEffects[at.effect].parameters[key] ?? Animatable(value: parameter.defaultValue)
        if animatable.keyframes.isEmpty {
            animatable.value = v
        } else {
            guard let time else { throw EditError.outOfRange }
            animatable.keyframes.set(at: try keyframeTime(clip, time), value: v, easing: nil,
                                     tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].parameters[key] = animatable
    }

    /// Turns animation of an audio effect setting on (a first keyframe at `time` with its value now) or off (it
    /// keeps the value it has at `time`).
    public mutating func setAudioEffectKeyframing(_ on: Bool, parameter key: String, of effectID: UUID,
                                                  in clipID: UUID, at time: Time) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        let effect = clip.audioEffects[at.effect]
        guard let parameter = effect.kind.parameter(key) else { throw EditError.outOfRange }
        var animatable = effect.parameters[key] ?? Animatable(value: parameter.defaultValue)
        guard on != animatable.isAnimated else { return }
        if on {
            animatable.keyframes = [Keyframe(time: try keyframeTime(clip, time), value: parameter.clamp(animatable.value))]
        } else {
            // Turning it off works anywhere: a time outside the clip counts as its nearest end.
            let t = settings.frameRate.snap(time).clamped(clip.start, clip.end)
            animatable.value = effect.value(key, at: clip.sourceTime(at: t))
            animatable.keyframes = []
        }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].parameters[key] = animatable
    }

    /// Changes how an audio effect setting goes on from its keyframe at a timeline time (if there is one there).
    public mutating func setAudioEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID,
                                                      in clipID: UUID, at time: Time) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var animatable = clip.audioEffects[at.effect].parameters[key] else { throw EditError.outOfRange }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        guard animatable.keyframes.setEasing(easing, at: t,
                                             tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        else { return }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].parameters[key] = animatable
    }

    /// Removes an audio effect setting's keyframe at a timeline time, if there is one. The last one going turns
    /// animation off at its value.
    public mutating func removeAudioEffectKeyframe(parameter key: String, of effectID: UUID, in clipID: UUID,
                                                   at time: Time) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var animatable = clip.audioEffects[at.effect].parameters[key] else { throw EditError.outOfRange }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let last = animatable.keyframes.count == 1 ? animatable.keyframes[0].value : nil
        animatable.keyframes.remove(at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if animatable.keyframes.isEmpty, let last { animatable.value = last }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].parameters[key] = animatable
    }

    /// What is wrong with a clip's audio effects, for `problems()`.
    func audioEffectProblems(_ clip: Clip, on track: Track, seen: inout Set<UUID>) -> [String] {
        guard !clip.audioEffects.isEmpty else { return [] }
        var out: [String] = []
        if !hasSound(clip) { out.append("audio effects on a clip without sound on \(track.name)") }
        for effect in clip.audioEffects {
            if !seen.insert(effect.id).inserted { out.append("effect id used twice") }
            if (effect.kind == .mood) != (effect.mood != nil) {
                out.append("audio effect \(effect.kind.rawValue) with the wrong mood on \(track.name)")
            }
            if (effect.kind == .enhanceVoice) != (effect.voiceMic != nil) {
                out.append("audio effect \(effect.kind.rawValue) with the wrong microphone on \(track.name)")
            }
            if Set(effect.parameters.keys) != Set(effect.kind.parameters.map(\.key)) {
                out.append("audio effect \(effect.kind.rawValue) with the wrong settings on \(track.name)")
            }
            for p in effect.kind.parameters {
                guard let a = effect.parameters[p.key] else { continue }
                if !a.value.isFinite || !p.range.contains(a.value) || !a.keyframes.isSound(in: p.range) {
                    out.append("audio effect setting \(p.key) out of range or keyframes out of order on \(track.name)")
                }
            }
        }
        return out
    }
}
