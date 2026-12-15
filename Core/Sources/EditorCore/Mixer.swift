import Foundation

// The audio track mixer: each track's fader (`Track.volume`), pan, mute and solo, and the master fader
// (`Project.masterVolume`). Faders are linear gains (1 = as recorded, 4 = +12 dB), like a clip's volume.

public enum Mixer {
    /// Faders go from silence to +12 dB.
    public static let volumeRange: ClosedRange<Double> = 0...4
    public static let panRange: ClosedRange<Double> = -1...1

    /// The left and right gains of a pan, as a balance with equal power: centred both are 1 (a stereo sound is
    /// unchanged); turned right, the left side fades out along a quarter cosine (and the other way round).
    public static func panGains(_ pan: Double) -> (left: Double, right: Double) {
        let p = pan.isFinite ? min(max(pan, -1), 1) : 0
        return (p > 0 ? cos(p * .pi / 2) : 1, p < 0 ? cos(-p * .pi / 2) : 1)
    }

    /// dB of a linear gain (−∞ for 0).
    public static func decibels(_ gain: Double) -> Double { gain > 0 ? 20 * log10(gain) : -.infinity }
    public static func gain(decibels db: Double) -> Double { db.isFinite ? pow(10, db / 20) : 0 }
}

extension Project {
    /// Whether any track or submix is soloed: then only soloed tracks, and tracks going into a soloed submix, are
    /// heard.
    public var hasSolo: Bool { tracks.contains { $0.solo } || (mixStore?.submixes.contains { $0.solo } ?? false) }

    /// Whether a track's sound is heard through its output: not muted, no submix on the way muted, and soloed (or
    /// going into a soloed submix) if anything is. Its sends may still be heard when this is false
    /// (`mixPaths(for:)`).
    public func isAudible(_ track: Track) -> Bool {
        isAudible(track, through: submixChain(from: mixStore?.track(track.id)?.output), solo: hasSolo)
    }

    /// What the mix does to a track's sound through its output: its fader times the faders of the submixes on the
    /// way and the master, or 0 when it isn't heard there. Effects and pans aside.
    public func mixGain(of track: Track) -> Double {
        mixPaths(for: track).first { $0.send == nil }?.gain ?? 0
    }

    func locatedTrack(_ trackID: UUID) throws -> Int {
        guard let t = tracks.firstIndex(where: { $0.id == trackID }) else { throw EditError.noSuchTrack }
        return t
    }

    // MARK: Mixer edits (allowed on locked tracks: they change the mix, not the edit)

    public mutating func setTrackVolume(_ trackID: UUID, to volume: Double) throws {
        guard volume.isFinite else { throw EditError.outOfRange }
        tracks[try locatedTrack(trackID)].volume = Mixer.clamp(volume)
    }

    public mutating func setTrackPan(_ trackID: UUID, to pan: Double) throws {
        guard pan.isFinite else { throw EditError.outOfRange }
        tracks[try locatedTrack(trackID)].pan = min(max(pan, -1), 1)
    }

    public mutating func setTrackMuted(_ trackID: UUID, _ muted: Bool) throws {
        tracks[try locatedTrack(trackID)].muted = muted
    }

    /// `exclusive`: every other track's solo goes off (a long press on solo in most mixers).
    public mutating func setTrackSolo(_ trackID: UUID, _ solo: Bool, exclusive: Bool = false) throws {
        let t = try locatedTrack(trackID)
        if exclusive, solo { clearSolos() }
        tracks[t].solo = solo
    }

    public mutating func setMasterVolume(_ volume: Double) throws {
        guard volume.isFinite else { throw EditError.outOfRange }
        masterVolume = Mixer.clamp(volume)
    }

    /// Turns a clip's volume (and its volume keyframes) up or down by `decibels`, kept within 0…4. Gives back the
    /// change in dB it really got (less when a value hit the top). For loudness normalisation.
    @discardableResult
    public mutating func changeClipGain(_ clipID: UUID, by decibels: Double) throws -> Double {
        guard decibels.isFinite else { throw EditError.outOfRange }
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var clip = tracks[at.track].clips[at.clip]
        let loudest = max(clip.volume, clip.keyframes.volume.map(\.value).max() ?? 0)
        var factor = Mixer.gain(decibels: decibels)
        // The loudest point decides how far up it can go.
        if loudest > 0, loudest * factor > Mixer.volumeRange.upperBound { factor = Mixer.volumeRange.upperBound / loudest }
        clip.volume = Mixer.clamp(clip.volume * factor)
        clip.keyframes.volume = clip.keyframes.volume.map { k in
            var k = k
            k.value = Mixer.clamp(k.value * factor)
            return k
        }
        tracks[at.track].clips[at.clip] = clip
        return Mixer.decibels(factor)
    }

    /// For `problems()`.
    func mixerProblems() -> [String] {
        var out: [String] = []
        if !masterVolume.isFinite || !Mixer.volumeRange.contains(masterVolume) { out.append("master volume out of range") }
        for track in tracks {
            if !track.volume.isFinite || !Mixer.volumeRange.contains(track.volume) { out.append("volume out of range on \(track.name)") }
            if !track.pan.isFinite || !Mixer.panRange.contains(track.pan) { out.append("pan out of range on \(track.name)") }
        }
        return out
    }
}

extension AudioEffectKind {
    /// Whether the kind takes a learned `NoiseProfile`: noise reduction and "Enhance voice".
    public var learnsNoise: Bool { self == .denoise || self == .enhanceVoice }
}

extension Mixer {
    static func clamp(_ v: Double) -> Double { v.isFinite ? min(max(v, volumeRange.lowerBound), volumeRange.upperBound) : 1 }
}

// MARK: Noise profiles on effects

extension Project {
    /// Stores a learned noise profile on a noise reduction or "Enhance voice" effect (nil: back to following the
    /// noise as it plays).
    public mutating func setNoiseProfile(_ profile: NoiseProfile?, of effectID: UUID, in clipID: UUID) throws {
        let at = try locatedAudioEffect(effectID, in: clipID)
        guard tracks[at.track].clips[at.clip].audioEffects[at.effect].kind.learnsNoise else { throw EditError.outOfRange }
        if let profile, !profile.isSound { throw EditError.outOfRange }
        tracks[at.track].clips[at.clip].audioEffects[at.effect].noiseProfile = profile
    }

    /// The clip that plays a clip's sound: itself, or its linked sound clip (for a picture whose sound is on an
    /// audio track). nil when neither has sound.
    public func soundClip(for clipID: UUID) -> Clip? {
        guard let clip = clip(clipID) else { return nil }
        if playsOwnSound(clip) { return clip }
        return linkedSound(of: clip)
    }
}
