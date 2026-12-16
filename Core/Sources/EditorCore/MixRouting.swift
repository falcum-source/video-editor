import Foundation

// The audio track mixer past faders (Mixer.swift): effects on tracks, submixes (buses) and the master, where each
// track's sound goes, and sends. Like Premiere Pro's audio track mixer:
//
//   clip volume and fades → clip effects → track effects → track fader → track pan ─┬→ submix … → master
//                                                                                   └→ sends (level) → submix …
//   submix: its effects → its fader → its pan → its output (another submix or the master)
//   master: its effects → the master fader
//
// Everything is kept in `Project.mix`, saved under "mix" only when something is set, so project files without
// routing stay exactly as they were (the Windows app's comparison with these rules reads them).

/// A strip of the mixer: a track, a submix or the master. Names an effect chain and a meter.
public enum MixStrip: Hashable, Codable, Sendable {
    case track(UUID)
    case submix(UUID)
    case master
}

/// Part of a track's sound sent to a submix as well as to its output (a reverb bus, say).
public struct AudioSend: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// The submix it goes to.
    public var submix: UUID
    /// Linear gain, 0…4 like a fader (1 = as the track sounds).
    public var level: Double
    /// Taken before the track's fader and pan (after its effects); false: after them, so the fader moves it too.
    public var preFader: Bool

    public init(id: UUID = UUID(), submix: UUID, level: Double = 1, preFader: Bool = false) {
        self.id = id; self.submix = submix; self.level = level; self.preFader = preFader
    }

    private enum CodingKeys: String, CodingKey { case id, submix, level, preFader }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        submix = try c.decode(UUID.self, forKey: .submix)
        level = try c.decodeIfPresent(Double.self, forKey: .level) ?? 1
        preFader = try c.decodeIfPresent(Bool.self, forKey: .preFader) ?? false
    }
}

/// A track's place in the mix past its fader: its effects, its output and its sends.
public struct TrackMix: Hashable, Codable, Sendable {
    public var trackID: UUID
    /// Run in order after the clips' own effects, before the fader (Premiere's pre-fader inserts). Keyframe times
    /// are timeline times.
    public var effects: [AudioEffect]
    /// The submix the track goes to; nil: the master.
    public var output: UUID?
    public var sends: [AudioSend]
    /// The fader's and the pan's automation, at timeline times; when there are any they take over from the track's
    /// own volume and pan (`Track.volume`, `Track.pan`), which stay as the values the fader shows without them.
    public var volumeKeyframes: [Keyframe]
    public var panKeyframes: [Keyframe]
    /// Set only on a project made for playing (`flattenedForPlayback`): the content of a compound clip is metered
    /// as the track the compound clip is on. Never saved.
    public internal(set) var meterTrack: UUID? = nil

    public init(trackID: UUID, effects: [AudioEffect] = [], output: UUID? = nil, sends: [AudioSend] = [],
                volumeKeyframes: [Keyframe] = [], panKeyframes: [Keyframe] = []) {
        self.trackID = trackID; self.effects = effects; self.output = output; self.sends = sends
        self.volumeKeyframes = volumeKeyframes; self.panKeyframes = panKeyframes
    }

    /// Nothing set: the track goes straight to the master with no effects.
    public var isDefault: Bool {
        effects.isEmpty && output == nil && sends.isEmpty && volumeKeyframes.isEmpty && panKeyframes.isEmpty
    }

    private enum CodingKeys: String, CodingKey { case trackID, effects, output, sends, volumeKeyframes, panKeyframes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackID = try c.decode(UUID.self, forKey: .trackID)
        effects = try c.decodeIfPresent([AudioEffect].self, forKey: .effects) ?? []
        output = try c.decodeIfPresent(UUID.self, forKey: .output)
        sends = try c.decodeIfPresent([AudioSend].self, forKey: .sends) ?? []
        volumeKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .volumeKeyframes) ?? []
        panKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .panKeyframes) ?? []
    }

    // Automation is written only when there is some, so projects without it save exactly as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(trackID, forKey: .trackID)
        try c.encode(effects, forKey: .effects)
        try c.encodeIfPresent(output, forKey: .output)
        try c.encode(sends, forKey: .sends)
        try c.encodeIfPresent(volumeKeyframes.isEmpty ? nil : volumeKeyframes, forKey: .volumeKeyframes)
        try c.encodeIfPresent(panKeyframes.isEmpty ? nil : panKeyframes, forKey: .panKeyframes)
    }
}

/// A submix (bus): tracks and sends go into it, and it goes on to another submix or the master.
public struct Submix: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var effects: [AudioEffect]
    /// Fader (0…4, 1) and pan (−1…1), as a track's.
    public var volume: Double
    public var pan: Double
    public var muted: Bool
    public var solo: Bool
    /// Another submix; nil: the master. Never a loop (`setSubmixOutput` refuses one).
    public var output: UUID?
    /// The fader's and the pan's automation, at timeline times, as a track's (`TrackMix.volumeKeyframes`).
    public var volumeKeyframes: [Keyframe]
    public var panKeyframes: [Keyframe]

    public init(id: UUID = UUID(), name: String, effects: [AudioEffect] = [], volume: Double = 1, pan: Double = 0,
                muted: Bool = false, solo: Bool = false, output: UUID? = nil, volumeKeyframes: [Keyframe] = [],
                panKeyframes: [Keyframe] = []) {
        self.id = id; self.name = name; self.effects = effects; self.volume = volume; self.pan = pan
        self.muted = muted; self.solo = solo; self.output = output
        self.volumeKeyframes = volumeKeyframes; self.panKeyframes = panKeyframes
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, effects, volume, pan, muted, solo, output, volumeKeyframes, panKeyframes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Submix"
        effects = try c.decodeIfPresent([AudioEffect].self, forKey: .effects) ?? []
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        output = try c.decodeIfPresent(UUID.self, forKey: .output)
        volumeKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .volumeKeyframes) ?? []
        panKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .panKeyframes) ?? []
    }

    // Automation is written only when there is some, so projects without it save exactly as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(effects, forKey: .effects)
        try c.encode(volume, forKey: .volume)
        try c.encode(pan, forKey: .pan)
        try c.encode(muted, forKey: .muted)
        try c.encode(solo, forKey: .solo)
        try c.encodeIfPresent(output, forKey: .output)
        try c.encodeIfPresent(volumeKeyframes.isEmpty ? nil : volumeKeyframes, forKey: .volumeKeyframes)
        try c.encodeIfPresent(panKeyframes.isEmpty ? nil : panKeyframes, forKey: .panKeyframes)
    }
}

/// The routing of the whole mix. `Project.mix`.
public struct MixRouting: Hashable, Codable, Sendable {
    /// Only on a playback copy. Inner mixer strips, then the live outer
    /// host. A placement must not change another use of the same sequence.
    var placedStrips: [UUID: [NestedMixStrip]] = [:]
    /// In the mixer's order.
    public var submixes: [Submix]
    /// Only tracks with something set; a track without an entry goes to the master with no effects. An entry can
    /// outlive its track (a removed track comes back with its routing on undo) and is then ignored.
    public var tracks: [TrackMix]
    /// The master's effects, after every track and submix and before the master fader (and before an export's
    /// loudness target and its limiter).
    public var masterEffects: [AudioEffect]
    /// The master fader's automation, at timeline times (it takes over from `Project.masterVolume`). The master has
    /// no pan.
    public var masterVolumeKeyframes: [Keyframe]

    public init(submixes: [Submix] = [], tracks: [TrackMix] = [], masterEffects: [AudioEffect] = [],
                masterVolumeKeyframes: [Keyframe] = []) {
        self.submixes = submixes; self.tracks = tracks; self.masterEffects = masterEffects
        self.masterVolumeKeyframes = masterVolumeKeyframes
    }

    public var isEmpty: Bool {
        submixes.isEmpty && masterEffects.isEmpty && masterVolumeKeyframes.isEmpty && tracks.allSatisfy(\.isDefault)
    }

    public func track(_ id: UUID) -> TrackMix? { tracks.first { $0.trackID == id } }
    public func submix(_ id: UUID) -> Submix? { submixes.first { $0.id == id } }

    private enum CodingKeys: String, CodingKey { case submixes, tracks, masterEffects, masterVolumeKeyframes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        submixes = try c.decodeIfPresent([Submix].self, forKey: .submixes) ?? []
        tracks = try c.decodeIfPresent([TrackMix].self, forKey: .tracks) ?? []
        masterEffects = try c.decodeIfPresent([AudioEffect].self, forKey: .masterEffects) ?? []
        masterVolumeKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .masterVolumeKeyframes) ?? []
    }

    // Automation is written only when there is some, so projects without it save exactly as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(submixes, forKey: .submixes)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(masterEffects, forKey: .masterEffects)
        try c.encodeIfPresent(masterVolumeKeyframes.isEmpty ? nil : masterVolumeKeyframes, forKey: .masterVolumeKeyframes)
    }
}

/// What a strip's automation moves: its fader or its pan.
public enum MixAutomationParameter: String, Hashable, Codable, Sendable, CaseIterable {
    case volume, pan

    /// Kept inside the fader's range (0…4) or the pan's (−1…1).
    func clamp(_ value: Double) -> Double { self == .volume ? Mixer.clamp(value) : Project.clampPan(value) }

    /// How far a thinned pass may stray from what was recorded: a hundredth of unity gain (well under 0.1 dB near
    /// unity), and half a hundredth of the pan's swing.
    var thinningTolerance: Double { self == .volume ? 0.01 : 0.005 }
}

// MARK: What a track's sound goes through

/// One step on the way from a track to the speakers: its effects (switched-on ones, in order), then `gain`, then
/// `pan` (an equal-power balance on the first two channels, `Mixer.panGains`).
public struct MixStage: Hashable, Sendable {
    public enum Role: Hashable, Sendable {
        case strip(MixStrip)
        /// A send's level (`AudioSend.id`).
        case send(UUID)
    }
    public var role: Role
    public var effects: [AudioEffect]
    public var gain: Double
    public var pan: Double
    /// The fader's and the pan's automation at timeline times. When there are any they give the gain or the pan
    /// over time instead of `gain` / `pan`, which stay as the fader's values without automation.
    public var gainKeyframes: [Keyframe]
    public var panKeyframes: [Keyframe]
    /// Whether the sound after this stage counts on the strip's meter. A track is metered on its own output only
    /// (not again through its sends); submixes and the master on every path into them.
    public var metered: Bool

    public init(role: Role, effects: [AudioEffect] = [], gain: Double = 1, pan: Double = 0, metered: Bool = false,
                gainKeyframes: [Keyframe] = [], panKeyframes: [Keyframe] = []) {
        self.role = role; self.effects = effects; self.gain = gain; self.pan = pan; self.metered = metered
        self.gainKeyframes = gainKeyframes; self.panKeyframes = panKeyframes
    }

    public var hasAutomation: Bool { !gainKeyframes.isEmpty || !panKeyframes.isEmpty }

    /// What decides whether sound gets through this stage: its fader, or, with automation, 1 when any keyframe is
    /// above 0 (it opens at some point) and 0 when none is.
    var audibleGain: Double { gainKeyframes.isEmpty ? gain : (gainKeyframes.contains { $0.value > 0 } ? 1 : 0) }

    public var strip: MixStrip? { if case .strip(let s) = role { return s } else { return nil } }
}

/// One way a track's sound reaches the master: its output, or one of its sends. Stages in order; the first is
/// always the track's own.
public struct MixPath: Hashable, Sendable {
    /// nil: the track's output; else the send it goes through.
    public var send: UUID?
    public var stages: [MixStage]

    public init(send: UUID? = nil, stages: [MixStage]) { self.send = send; self.stages = stages }

    /// All the stages' gains multiplied.
    public var gain: Double { stages.reduce(1) { $0 * $1.gain } }
    public var hasEffects: Bool { stages.contains { !$0.effects.isEmpty } }
    /// Whether a fader or a pan on the way moves over time.
    public var hasAutomation: Bool { stages.contains(where: \.hasAutomation) }

    /// With no effects and no automation anywhere the order of gains doesn't matter: the path with every stage's
    /// gain at 1 and their product, to be put in the clips' volume curves instead. Otherwise unchanged and 1 (a
    /// gain that moves over time can't be folded into one number).
    public func foldingGains() -> (path: MixPath, gain: Double) {
        guard !hasEffects, !hasAutomation else { return (self, 1) }
        var out = self
        for i in out.stages.indices { out.stages[i].gain = 1 }
        return (out, gain)
    }

    /// The path run on planar sound, for tests and other ports: per stage the effects (`effect` does one, in
    /// place), the gain, the pan, then the meter. The engine's tap does the same (AudioLaneProgram.swift).
    /// It has no clock, so it plays the faders' static `gain` and `pan` and leaves their automation out.
    public func render(_ channels: inout [[Float]], effect: (AudioEffect, inout [[Float]]) -> Void,
                       meter: (MixStrip, [[Float]]) -> Void = { _, _ in }) {
        for stage in stages {
            for e in stage.effects { effect(e, &channels) }
            if stage.gain != 1 {
                let g = Float(stage.gain)
                for c in channels.indices { for i in channels[c].indices { channels[c][i] *= g } }
            }
            if stage.pan != 0, channels.count >= 2 {
                let (l, r) = Mixer.panGains(stage.pan)
                for i in channels[0].indices { channels[0][i] *= Float(l) }
                for i in channels[1].indices { channels[1][i] *= Float(r) }
            }
            if stage.metered, let strip = stage.strip { meter(strip, channels) }
        }
    }
}

extension Project {
    /// The mix's routing; setting one with nothing in it stores nothing.
    public var mix: MixRouting {
        get { mixStore ?? MixRouting() }
        set { mixStore = newValue.isEmpty ? nil : newValue }
    }

    /// A track's entry (a default one when nothing is set).
    public func trackMix(_ trackID: UUID) -> TrackMix { mix.track(trackID) ?? TrackMix(trackID: trackID) }
    public func submix(_ id: UUID) -> Submix? { mix.submix(id) }

    /// A strip's effects, in order ([] for a strip that isn't there).
    public func mixEffects(_ strip: MixStrip) -> [AudioEffect] {
        switch strip {
        case .master: return mix.masterEffects
        case .track(let id): return mix.track(id)?.effects ?? []
        case .submix(let id): return mix.submix(id)?.effects ?? []
        }
    }

    /// The submixes from an output on to the master, in order (a loop, never made by the edits, is cut).
    public func submixChain(from output: UUID?) -> [Submix] {
        let routing = mix
        var out: [Submix] = [], seen = Set<UUID>(), next = output
        while let id = next, let s = routing.submix(id), seen.insert(id).inserted {
            out.append(s)
            next = s.output
        }
        return out
    }

    /// Whether sound from a track through these submixes is heard: nothing on the way muted, and, when anything
    /// is soloed, the track or one of the submixes soloed.
    func isAudible(_ track: Track, through chain: [Submix], solo: Bool) -> Bool {
        guard !track.muted, !chain.contains(where: \.muted) else { return false }
        return !solo || track.solo || chain.contains(where: \.solo)
    }

    /// Every way a heard track's sound reaches the master: its output first (when heard), then its heard sends.
    /// [] for a track that isn't heard at all. A path with a fader at 0 on the way, and no automation bringing it
    /// up, is left out. What the engine plays (CompositionBuilder.swift).
    public func mixPaths(for track: Track) -> [MixPath] {
        guard !track.muted else { return [] }
        let routing = mix
        let entry = routing.track(track.id) ?? TrackMix(trackID: track.id)
        let solo = hasSolo
        let effects = entry.effects.filter(\.enabled)
        let strip = MixStrip.track(entry.meterTrack ?? track.id)
        let master = MixStage(role: .strip(.master), effects: routing.masterEffects.filter(\.enabled),
                              gain: Mixer.clamp(masterVolume), metered: true,
                              gainKeyframes: routing.masterVolumeKeyframes)
        if let strips = routing.placedStrips[track.id] {
            return nestedPaths(strips, requireSolo: solo && !track.solo, master: master)
        }
        func tail(_ chain: [Submix]) -> [MixStage] {
            chain.map { MixStage(role: .strip(.submix($0.id)), effects: $0.effects.filter(\.enabled),
                                 gain: Mixer.clamp($0.volume), pan: Self.clampPan($0.pan), metered: true,
                                 gainKeyframes: $0.volumeKeyframes, panKeyframes: $0.panKeyframes) } + [master]
        }
        // The track's fader and pan, on its output and on its post-fader sends.
        func faded(metered: Bool) -> MixStage {
            MixStage(role: .strip(strip), effects: effects, gain: Mixer.clamp(track.volume), pan: Self.clampPan(track.pan),
                     metered: metered, gainKeyframes: entry.volumeKeyframes, panKeyframes: entry.panKeyframes)
        }
        var out: [MixPath] = []
        let main = submixChain(from: entry.output)
        if isAudible(track, through: main, solo: solo) {
            out.append(MixPath(stages: [faded(metered: true)] + tail(main)))
        }
        for send in entry.sends where routing.submix(send.submix) != nil {
            let level = Mixer.clamp(send.level)
            let chain = submixChain(from: send.submix)
            guard level > 0, isAudible(track, through: chain, solo: solo) else { continue }
            // Taken before the fader, so its automation doesn't reach it either.
            let own = send.preFader ? MixStage(role: .strip(strip), effects: effects) : faded(metered: false)
            out.append(MixPath(send: send.id, stages: [own, MixStage(role: .send(send.id), gain: level)] + tail(chain)))
        }
        // A fader down to nothing on the way: nothing to play there. Without automation this is the product of the
        // gains, as before; a stage with automation counts by whether any of its keyframes is above 0.
        return out.filter { path in
            path.stages.reduce(1.0) { $0 * $1.audibleGain } > 0
        }
    }

    static func clampPan(_ pan: Double) -> Double { pan.isFinite ? min(max(pan, -1), 1) : 0 }

    // MARK: Routing edits (allowed on locked tracks, like the faders: they change the mix, not the edit)

    /// Changes a track's entry, dropping it again when it ends up with nothing set.
    private mutating func changeTrackMix<T>(_ trackID: UUID, _ body: (inout TrackMix) throws -> T) throws -> T {
        _ = try locatedTrack(trackID)
        var routing = mix
        var entry = routing.track(trackID) ?? TrackMix(trackID: trackID)
        let result = try body(&entry)
        routing.tracks.removeAll { $0.trackID == trackID }
        if !entry.isDefault { routing.tracks.append(entry) }
        mix = routing
        return result
    }

    private mutating func changeSubmix<T>(_ id: UUID, _ body: (inout Submix) throws -> T) throws -> T {
        var routing = mix
        guard let i = routing.submixes.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchTrack }
        let result = try body(&routing.submixes[i])
        mix = routing
        return result
    }

    /// A new submix at the end of the mixer, going to the master. Named "Submix 1", "Submix 2"… when no name is
    /// given.
    @discardableResult
    public mutating func addSubmix(name: String? = nil) -> Submix {
        var routing = mix
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var n = routing.submixes.count + 1
        while given.isEmpty, routing.submixes.contains(where: { $0.name == "Submix \(n)" }) { n += 1 }
        let submix = Submix(name: given.isEmpty ? "Submix \(n)" : given)
        routing.submixes.append(submix)
        mix = routing
        return submix
    }

    /// Takes a submix out. What went into it goes where it went instead; sends to it are removed.
    public mutating func removeSubmix(_ id: UUID) throws {
        var routing = mix
        guard let gone = routing.submix(id) else { throw EditError.noSuchTrack }
        routing.submixes.removeAll { $0.id == id }
        for i in routing.submixes.indices where routing.submixes[i].output == id { routing.submixes[i].output = gone.output }
        for i in routing.tracks.indices {
            if routing.tracks[i].output == id { routing.tracks[i].output = gone.output }
            routing.tracks[i].sends.removeAll { $0.submix == id }
        }
        routing.tracks.removeAll(where: \.isDefault)
        mix = routing
    }

    public mutating func renameSubmix(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EditError.outOfRange }
        try changeSubmix(id) { $0.name = trimmed }
    }

    /// Moves a submix to another place in the mixer (kept inside the list).
    public mutating func moveSubmix(_ id: UUID, to index: Int) throws {
        var routing = mix
        guard let i = routing.submixes.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchTrack }
        let s = routing.submixes.remove(at: i)
        routing.submixes.insert(s, at: min(max(index, 0), routing.submixes.count))
        mix = routing
    }

    public mutating func setSubmixVolume(_ id: UUID, to volume: Double) throws {
        guard volume.isFinite else { throw EditError.outOfRange }
        try changeSubmix(id) { $0.volume = Mixer.clamp(volume) }
    }

    public mutating func setSubmixPan(_ id: UUID, to pan: Double) throws {
        guard pan.isFinite else { throw EditError.outOfRange }
        try changeSubmix(id) { $0.pan = Self.clampPan(pan) }
    }

    public mutating func setSubmixMuted(_ id: UUID, _ muted: Bool) throws {
        try changeSubmix(id) { $0.muted = muted }
    }

    /// `exclusive`: every other solo (tracks' and submixes') goes off.
    public mutating func setSubmixSolo(_ id: UUID, _ solo: Bool, exclusive: Bool = false) throws {
        var p = self
        if exclusive, solo { p.clearSolos() }
        try p.changeSubmix(id) { $0.solo = solo }
        self = p
    }

    /// Every track's and submix's solo off.
    mutating func clearSolos() {
        for i in tracks.indices { tracks[i].solo = false }
        guard mixStore != nil else { return }
        var routing = mix
        for i in routing.submixes.indices { routing.submixes[i].solo = false }
        mix = routing
    }

    /// Where a submix goes: another submix, or nil for the master. A loop (into itself, or into one that already
    /// goes into it) is refused with `outOfRange`.
    public mutating func setSubmixOutput(_ id: UUID, to output: UUID?) throws {
        guard submix(id) != nil else { throw EditError.noSuchTrack }
        if let output {
            guard submix(output) != nil else { throw EditError.noSuchTrack }
            if output == id || submixChain(from: output).contains(where: { $0.id == id }) { throw EditError.outOfRange }
        }
        try changeSubmix(id) { $0.output = output }
    }

    /// Where a track goes: a submix, or nil for the master.
    public mutating func setTrackOutput(_ trackID: UUID, to output: UUID?) throws {
        if let output, submix(output) == nil { throw EditError.noSuchTrack }
        try changeTrackMix(trackID) { $0.output = output }
    }

    /// A new send from a track to a submix (a track may send to the same submix more than once).
    @discardableResult
    public mutating func addSend(from trackID: UUID, to submixID: UUID, level: Double = 1,
                                 preFader: Bool = false) throws -> AudioSend {
        guard level.isFinite else { throw EditError.outOfRange }
        guard submix(submixID) != nil else { throw EditError.noSuchTrack }
        let send = AudioSend(submix: submixID, level: Mixer.clamp(level), preFader: preFader)
        try changeTrackMix(trackID) { $0.sends.append(send) }
        return send
    }

    public mutating func removeSend(_ sendID: UUID, from trackID: UUID) throws {
        try changeTrackMix(trackID) { entry in
            guard entry.sends.contains(where: { $0.id == sendID }) else { throw EditError.noSuchEffect }
            entry.sends.removeAll { $0.id == sendID }
        }
    }

    public mutating func setSendLevel(_ sendID: UUID, of trackID: UUID, to level: Double) throws {
        guard level.isFinite else { throw EditError.outOfRange }
        try changeSend(sendID, of: trackID) { $0.level = Mixer.clamp(level) }
    }

    public mutating func setSendPreFader(_ sendID: UUID, of trackID: UUID, _ preFader: Bool) throws {
        try changeSend(sendID, of: trackID) { $0.preFader = preFader }
    }

    private mutating func changeSend(_ sendID: UUID, of trackID: UUID, _ body: (inout AudioSend) -> Void) throws {
        try changeTrackMix(trackID) { entry in
            guard let i = entry.sends.firstIndex(where: { $0.id == sendID }) else { throw EditError.noSuchEffect }
            body(&entry.sends[i])
        }
    }

    // MARK: Strip effects (track, submix and master inserts). Keyframe times are timeline times.

    private mutating func changeMixEffects<T>(_ strip: MixStrip, _ body: (inout [AudioEffect]) throws -> T) throws -> T {
        switch strip {
        case .master:
            var routing = mix
            let result = try body(&routing.masterEffects)
            mix = routing
            return result
        case .track(let id): return try changeTrackMix(id) { try body(&$0.effects) }
        case .submix(let id): return try changeSubmix(id) { try body(&$0.effects) }
        }
    }

    private mutating func changeMixEffect<T>(_ effectID: UUID, in strip: MixStrip,
                                             _ body: (inout AudioEffect) throws -> T) throws -> T {
        try changeMixEffects(strip) { effects in
            guard let i = effects.firstIndex(where: { $0.id == effectID }) else { throw EditError.noSuchEffect }
            return try body(&effects[i])
        }
    }

    /// Adds an effect at its defaults after the strip's other effects.
    @discardableResult
    public mutating func addMixEffect(_ kind: AudioEffectKind, to strip: MixStrip) throws -> AudioEffect {
        let effect = AudioEffect(kind: kind)
        try changeMixEffects(strip) { $0.append(effect) }
        return effect
    }

    public mutating func removeMixEffect(_ effectID: UUID, from strip: MixStrip) throws {
        try changeMixEffects(strip) { effects in
            guard effects.contains(where: { $0.id == effectID }) else { throw EditError.noSuchEffect }
            effects.removeAll { $0.id == effectID }
        }
    }

    /// Puts an effect at another place in the strip's order (kept inside the list).
    public mutating func moveMixEffect(_ effectID: UUID, in strip: MixStrip, to index: Int) throws {
        try changeMixEffects(strip) { effects in
            guard let i = effects.firstIndex(where: { $0.id == effectID }) else { throw EditError.noSuchEffect }
            let e = effects.remove(at: i)
            effects.insert(e, at: min(max(index, 0), effects.count))
        }
    }

    /// Off: bypassed (kept, with its settings, but not heard).
    public mutating func setMixEffectEnabled(_ effectID: UUID, in strip: MixStrip, _ enabled: Bool) throws {
        try changeMixEffect(effectID, in: strip) { $0.enabled = enabled }
    }

    private var mixKeyframeTolerance: Time { Clip.keyframeTolerance(frame: frame, speed: 1) }

    /// A timeline time for a strip keyframe: on a frame, not before the start.
    private func mixKeyframeTime(_ time: Time) throws -> Time {
        let t = settings.frameRate.snap(time)
        guard t >= .zero else { throw EditError.outOfRange }
        return t
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time`, which must then be given. Kept inside the range.
    public mutating func setMixEffectParameter(_ key: String, of effectID: UUID, in strip: MixStrip, to value: Double,
                                               at time: Time?) throws {
        let tolerance = mixKeyframeTolerance
        let t = try time.map(mixKeyframeTime)
        try changeMixEffect(effectID, in: strip) { effect in
            guard let parameter = effect.kind.parameter(key), value.isFinite else { throw EditError.outOfRange }
            let v = parameter.clamp(value)
            var animatable = effect.parameters[key] ?? Animatable(value: parameter.defaultValue)
            if animatable.keyframes.isEmpty {
                animatable.value = v
            } else {
                guard let t else { throw EditError.outOfRange }
                animatable.keyframes.set(at: t, value: v, easing: nil, tolerance: tolerance)
            }
            effect.parameters[key] = animatable
        }
    }

    /// Turns animation of a strip effect's setting on (a first keyframe at `time` with its value now) or off (it
    /// keeps the value it has at `time`).
    public mutating func setMixEffectKeyframing(_ on: Bool, parameter key: String, of effectID: UUID,
                                                in strip: MixStrip, at time: Time) throws {
        let t = on ? try mixKeyframeTime(time) : max(settings.frameRate.snap(time), .zero)
        try changeMixEffect(effectID, in: strip) { effect in
            guard let parameter = effect.kind.parameter(key) else { throw EditError.outOfRange }
            var animatable = effect.parameters[key] ?? Animatable(value: parameter.defaultValue)
            guard on != animatable.isAnimated else { return }
            if on {
                animatable.keyframes = [Keyframe(time: t, value: parameter.clamp(animatable.value))]
            } else {
                animatable.value = effect.value(key, at: t)
                animatable.keyframes = []
            }
            effect.parameters[key] = animatable
        }
    }

    /// Changes how a strip effect's setting goes on from its keyframe at `time` (if there is one there).
    public mutating func setMixEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID,
                                                    in strip: MixStrip, at time: Time) throws {
        let tolerance = mixKeyframeTolerance
        let t = settings.frameRate.snap(time)
        try changeMixEffect(effectID, in: strip) { effect in
            guard var animatable = effect.parameters[key] else { throw EditError.outOfRange }
            guard animatable.keyframes.setEasing(easing, at: t, tolerance: tolerance) else { return }
            effect.parameters[key] = animatable
        }
    }

    /// Removes a strip effect's keyframe at `time`, if there is one. The last one going turns animation off at its
    /// value.
    public mutating func removeMixEffectKeyframe(parameter key: String, of effectID: UUID, in strip: MixStrip,
                                                 at time: Time) throws {
        let tolerance = mixKeyframeTolerance
        let t = settings.frameRate.snap(time)
        try changeMixEffect(effectID, in: strip) { effect in
            guard var animatable = effect.parameters[key] else { throw EditError.outOfRange }
            let last = animatable.keyframes.count == 1 ? animatable.keyframes[0].value : nil
            animatable.keyframes.remove(at: t, tolerance: tolerance)
            if animatable.keyframes.isEmpty, let last { animatable.value = last }
            effect.parameters[key] = animatable
        }
    }

    /// Whether a strip effect's setting has a keyframe at a timeline time (within half a frame), for a filled
    /// keyframe button.
    public func hasMixKeyframe(parameter key: String, of effectID: UUID, in strip: MixStrip, at time: Time) -> Bool {
        guard let effect = mixEffects(strip).first(where: { $0.id == effectID }),
              let keyframes = effect.parameters[key]?.keyframes else { return false }
        let t = settings.frameRate.snap(time), tolerance = mixKeyframeTolerance
        return keyframes.contains { abs(($0.time - t).flicks) < tolerance.flicks }
    }

    /// A learned noise profile on a strip's noise reduction or "Enhance voice" (nil: back to following the noise as
    /// it plays).
    public mutating func setMixNoiseProfile(_ profile: NoiseProfile?, of effectID: UUID, in strip: MixStrip) throws {
        if let profile, !profile.isSound { throw EditError.outOfRange }
        try changeMixEffect(effectID, in: strip) { effect in
            guard effect.kind.learnsNoise else { throw EditError.outOfRange }
            effect.noiseProfile = profile
        }
    }

    /// Which microphone a strip's "Enhance voice" is tuned for.
    public mutating func setMixVoiceMic(_ mic: VoiceMic, of effectID: UUID, in strip: MixStrip) throws {
        try changeMixEffect(effectID, in: strip) { effect in
            guard effect.kind == .enhanceVoice else { throw EditError.outOfRange }
            effect.voiceMic = mic
        }
    }

    /// Change the sound of one insert without replacing its automation,
    /// bypass state or place in the chain. Mixer keys use timeline time.
    public mutating func setMixMood(_ mood: SoundMood, of effectID: UUID, in strip: MixStrip) throws {
        try changeMixEffect(effectID, in: strip) { effect in
            guard effect.kind == .mood else { throw EditError.outOfRange }
            effect.mood = mood
        }
    }

    // MARK: Fader and pan automation (timeline times, linear between keyframes)

    /// The keyframes of a strip's fader or pan. The master has no pan: refused with `outOfRange`.
    private mutating func changeMixAutomation(_ parameter: MixAutomationParameter, of strip: MixStrip,
                                              _ body: (inout [Keyframe]) -> Void) throws {
        func pick<T>(_ value: inout T, _ volume: WritableKeyPath<T, [Keyframe]>, _ pan: WritableKeyPath<T, [Keyframe]>) {
            body(&value[keyPath: parameter == .volume ? volume : pan])
        }
        switch strip {
        case .master:
            guard parameter == .volume else { throw EditError.outOfRange }
            var routing = mix
            body(&routing.masterVolumeKeyframes)
            mix = routing
        case .track(let id): try changeTrackMix(id) { pick(&$0, \.volumeKeyframes, \.panKeyframes) }
        case .submix(let id): try changeSubmix(id) { pick(&$0, \.volumeKeyframes, \.panKeyframes) }
        }
    }

    /// A strip's fader or pan keyframes ([] for a strip that isn't there, and for the master's pan).
    public func mixAutomation(_ parameter: MixAutomationParameter, of strip: MixStrip) -> [Keyframe] {
        let routing = mix
        switch (strip, parameter) {
        case (.master, .volume): return routing.masterVolumeKeyframes
        case (.master, .pan): return []
        case (.track(let id), _):
            guard let t = routing.track(id) else { return [] }
            return parameter == .volume ? t.volumeKeyframes : t.panKeyframes
        case (.submix(let id), _):
            guard let s = routing.submix(id) else { return [] }
            return parameter == .volume ? s.volumeKeyframes : s.panKeyframes
        }
    }

    /// Writes one pass of a fader or a pan, as a mixer's touch or latch mode records it while the timeline plays.
    /// Each point goes on a frame (the last of several on one frame wins) and inside the range. The keyframes the
    /// pass covers (its first to its last point) are replaced by it, and then the whole list is thinned so a
    /// steady movement keeps only the keyframes it needs. Refused with `outOfRange` with no points, a value that
    /// isn't a number, a time before the start, or the master's pan.
    public mutating func setMixAutomation(_ points: [(time: Time, value: Double)], parameter: MixAutomationParameter,
                                          strip: MixStrip) throws {
        guard !points.isEmpty, points.allSatisfy({ $0.value.isFinite }) else { throw EditError.outOfRange }
        if case .master = strip, parameter == .pan { throw EditError.outOfRange }
        var pass: [Keyframe] = []
        for point in points {
            let t = try mixKeyframeTime(point.time)
            let v = parameter.clamp(point.value)
            if let i = pass.firstIndex(where: { $0.time == t }) { pass[i].value = v } else { pass.append(Keyframe(time: t, value: v)) }
        }
        pass.sort { $0.time < $1.time }
        let first = pass[0].time, last = pass[pass.count - 1].time
        try changeMixAutomation(parameter, of: strip) { keyframes in
            keyframes.removeAll { $0.time >= first && $0.time <= last }
            keyframes += pass
            keyframes.sort { $0.time < $1.time }
            keyframes = Self.thinned(keyframes, tolerance: parameter.thinningTolerance)
        }
    }

    /// Removes all of a strip's fader or pan automation (fine when there is none). The master's pan is refused.
    public mutating func clearMixAutomation(parameter: MixAutomationParameter, strip: MixStrip) throws {
        try changeMixAutomation(parameter, of: strip) { $0 = [] }
    }

    /// The automated value of a strip's fader or pan at a timeline time; nil when it has no automation.
    public func mixAutomationValue(_ parameter: MixAutomationParameter, strip: MixStrip, at time: Time) -> Double? {
        let keyframes = mixAutomation(parameter, of: strip)
        guard !keyframes.isEmpty else { return nil }
        return Keyframe.value(keyframes, at: time, fallback: 0)
    }

    /// Ramer–Douglas–Peucker on the values: keeps the ends and every keyframe that the straight line between the
    /// kept ones around it misses by more than `tolerance`. A recorded pass has a keyframe on every frame; most
    /// lie on a line and only make the list long. The Windows app does the very same sums in the same order, so
    /// both keep the same keyframes.
    static func thinned(_ keyframes: [Keyframe], tolerance: Double) -> [Keyframe] {
        guard keyframes.count > 2 else { return keyframes }
        var keep = [Bool](repeating: false, count: keyframes.count)
        keep[0] = true; keep[keyframes.count - 1] = true
        var spans = [(0, keyframes.count - 1)]
        while let (a, b) = spans.popLast() {
            guard b - a > 1 else { continue }
            let ta = Double(keyframes[a].time.flicks), tb = Double(keyframes[b].time.flicks)
            let va = keyframes[a].value, vb = keyframes[b].value
            var worst = a, worstMiss = -1.0
            for i in (a + 1)..<b {
                let f = (Double(keyframes[i].time.flicks) - ta) / (tb - ta)
                let miss = abs(keyframes[i].value - (va + (vb - va) * f))
                if miss > worstMiss { worst = i; worstMiss = miss }
            }
            guard worstMiss > tolerance else { continue }
            keep[worst] = true
            spans.append((a, worst))
            spans.append((worst, b))
        }
        return keyframes.indices.filter { keep[$0] }.map { keyframes[$0] }
    }

    // MARK: Playing compound clips

    /// For `flattenedForPlayback`: each compound clip's content track goes where the track the compound clip is on
    /// goes, with its effects and sends, and is metered as that track. `pairs` in the order they were made (outer
    /// before inner, so a content track's host already has its entry).
    mutating func inheritMix(_ pairs: [(child: UUID, host: UUID)], strips: [UUID: NestedMixStrip]) {
        guard !pairs.isEmpty else { return }
        var routing = mix
        let byID = strips.isEmpty ? [:] : Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (child, host) in pairs {
            var entry = routing.track(host) ?? TrackMix(trackID: host)
            let outer = routing.placedStrips[host]
            if let local = strips[child], let parent = byID[host] {
                routing.placedStrips[child] = [local] + (outer ?? [NestedMixStrip(parent, entry)])
            } else if let outer {
                routing.placedStrips[child] = outer
            }
            entry.meterTrack = entry.meterTrack ?? host
            entry.trackID = child
            routing.tracks.removeAll { $0.trackID == child }
            routing.tracks.append(entry)
        }
        // Stored as it is (the setter would drop entries that only carry `meterTrack`): never saved.
        mixStore = routing
    }

    // MARK: Checking

    /// For `problems()`.
    func mixRoutingProblems() -> [String] {
        guard let routing = mixStore, focusedSequence == nil else { return [] }
        var out: [String] = []
        var ids = Set<UUID>(), effectIDs = Set<UUID>()
        let submixIDs = Set(routing.submixes.map(\.id))
        func check(_ effects: [AudioEffect], _ place: String) {
            for effect in effects {
                if !effectIDs.insert(effect.id).inserted { out.append("mix effect id used twice") }
                if Set(effect.parameters.keys) != Set(effect.kind.parameters.map(\.key)) {
                    out.append("mix effect \(effect.kind.rawValue) with the wrong settings on \(place)")
                }
                if (effect.kind == .enhanceVoice) != (effect.voiceMic != nil) {
                    out.append("mix effect \(effect.kind.rawValue) with the wrong microphone on \(place)")
                }
                for p in effect.kind.parameters {
                    guard let a = effect.parameters[p.key] else { continue }
                    if !a.value.isFinite || !p.range.contains(a.value) || !a.keyframes.isSound(in: p.range) {
                        out.append("mix effect setting \(p.key) out of range or keyframes out of order on \(place)")
                    }
                }
            }
        }
        for s in routing.submixes {
            if !ids.insert(s.id).inserted { out.append("submix id used twice") }
            if s.name.isEmpty { out.append("submix without a name") }
            if !s.volume.isFinite || !Mixer.volumeRange.contains(s.volume) { out.append("volume out of range on \(s.name)") }
            if !s.pan.isFinite || !Mixer.panRange.contains(s.pan) { out.append("pan out of range on \(s.name)") }
            if let o = s.output, !submixIDs.contains(o) { out.append("\(s.name) goes to a submix that isn't there") }
            if !s.volumeKeyframes.isSound(in: Mixer.volumeRange) || !s.panKeyframes.isSound(in: Mixer.panRange) {
                out.append("automation out of range or out of order on \(s.name)")
            }
            if submixChain(from: s.output).contains(where: { $0.id == s.id }) || s.output == s.id {
                out.append("\(s.name) goes round in a loop")
            }
            check(s.effects, s.name)
        }
        var trackIDs = Set<UUID>()
        for t in routing.tracks {
            if !trackIDs.insert(t.trackID).inserted { out.append("track mix entry used twice") }
            if t.isDefault { out.append("empty track mix entry") }
            if let o = t.output, !submixIDs.contains(o) { out.append("a track goes to a submix that isn't there") }
            if !t.volumeKeyframes.isSound(in: Mixer.volumeRange) || !t.panKeyframes.isSound(in: Mixer.panRange) {
                out.append("automation out of range or out of order on a track's mix")
            }
            var sendIDs = Set<UUID>()
            for send in t.sends {
                if !sendIDs.insert(send.id).inserted { out.append("send id used twice") }
                if !submixIDs.contains(send.submix) { out.append("a send goes to a submix that isn't there") }
                if !send.level.isFinite || !Mixer.volumeRange.contains(send.level) { out.append("send level out of range") }
            }
            check(t.effects, "a track's mix")
        }
        check(routing.masterEffects, "the master")
        if !routing.masterVolumeKeyframes.isSound(in: Mixer.volumeRange) {
            out.append("automation out of range or out of order on the master")
        }
        return out
    }
}

// MARK: Limiter

/// A peak limiter with no look-ahead, so it adds no delay (an effects tap can't read ahead and must keep the sound
/// in sync with the picture): the gain drops at once to keep every sample at or under the ceiling, and comes back
/// up over `release`. All channels share one gain, so the stereo picture doesn't move. The `.limiter` effect.
/// An export's loudness target still adds the true-peak limiter (TruePeakLimiter.swift) after everything.
public final class PeakLimiter {
    public let sampleRate: Double
    private var ceiling: Float = 1
    private var inputGain: Float = 1
    private var recovery: Float = 0
    /// The gain now (1: nothing taken off).
    public private(set) var gain: Float = 1

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000
        set(ceiling: -1, releaseMs: 100, inputGain: 0)
    }

    /// `ceiling` and `inputGain` in dB, `releaseMs` the time to come back most of the way (about 63 %).
    public func set(ceiling: Double, releaseMs: Double, inputGain: Double) {
        self.ceiling = Float(Mixer.gain(decibels: min(ceiling, 0)))
        self.inputGain = Float(Mixer.gain(decibels: inputGain))
        let samples = max(1, releaseMs.isFinite ? releaseMs : 100) * sampleRate / 1000
        recovery = Float(1 - exp(-1 / samples))
    }

    public func reset() { gain = 1 }

    /// In place, planar.
    public func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        guard count > 0, frames > 0 else { return }
        var g = gain
        for i in 0..<frames {
            var peak: Float = 0
            for c in 0..<count {
                channels[c][i] *= inputGain
                peak = max(peak, abs(channels[c][i]))
            }
            g += (1 - g) * recovery
            if peak * g > ceiling { g = ceiling / peak }
            for c in 0..<count { channels[c][i] *= g }
        }
        gain = g
    }

    /// The same on arrays (tests, other ports).
    public func process(_ channels: inout [[Float]]) {
        let frames = channels.map(\.count).min() ?? 0
        guard frames > 0 else { return }
        let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels.count)
        defer { pointers.deallocate() }
        var buffers = channels.map { c -> UnsafeMutablePointer<Float> in
            let b = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            b.initialize(from: c, count: frames)
            return b
        }
        for (i, b) in buffers.enumerated() { pointers[i] = b }
        process(UnsafePointer(pointers), count: channels.count, frames: frames)
        for i in channels.indices {
            channels[i] = Array(UnsafeBufferPointer(start: buffers[i], count: frames))
            buffers[i].deallocate()
        }
        buffers.removeAll()
    }
}
