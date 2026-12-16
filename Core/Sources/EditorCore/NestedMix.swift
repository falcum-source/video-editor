import Foundation

/// One track at a compound boundary. Track faders and automation have to
/// stay separate when an inner fader moves or a send bypasses it.
struct NestedMixStrip: Hashable, Sendable {
    let strip: TrackMix
    let gain: Double
    let pan: Double
    let requireSoloBus: Bool

    init(_ track: Track, _ strip: TrackMix, requireSoloBus: Bool = false) {
        self.strip = strip
        gain = Mixer.clamp(track.volume)
        pan = Project.clampPan(track.pan)
        self.requireSoloBus = requireSoloBus
    }

    func stage(beforeFader: Bool, metered: Bool) -> MixStage {
        let role = MixStage.Role.strip(.track(strip.meterTrack ?? strip.trackID))
        let effects = strip.effects.filter(\.enabled)
        if beforeFader { return MixStage(role: role, effects: effects) }
        return MixStage(role: role, effects: effects, gain: gain, pan: pan, metered: metered,
                        gainKeyframes: strip.volumeKeyframes, panKeyframes: strip.panKeyframes)
    }
}

extension Project {
    /// A strip stays on the parent if it still controls the entire selection.
    /// Otherwise copy its local settings. The buses and master are shared.
    mutating func copyStrip(from source: UUID, to destination: UUID, origin: Time) {
        guard var strip = mixStore?.track(source), !strip.isDefault else { return }
        strip.trackID = destination
        strip.meterTrack = nil
        for i in strip.effects.indices { strip.effects[i].id = .derived(destination, strip.effects[i].id) }
        for i in strip.sends.indices { strip.sends[i].id = .derived(destination, strip.sends[i].id) }
        strip.moveKeys(from: origin, to: .zero, speed: 1)
        mixStore?.tracks.append(strip)
    }

    /// The same clock as contentTracks. Keep keys before and after the
    /// visible interval so a fade already in progress interpolates correctly.
    func nestedStrip(_ source: Track, placedBy clip: Clip, requireSoloBus: Bool) -> NestedMixStrip? {
        var entry = trackMix(source.id)
        guard !entry.isDefault || source.volume != 1 || source.pan != 0 else { return nil }
        let speed = clip.isRemapped && clip.duration > .zero
            ? Double(clip.sourceDuration.flicks) / Double(clip.duration.flicks) : clip.speed
        guard speed.isFinite, speed > 0 else { return nil }
        entry.moveKeys(from: clip.sourceStart, to: clip.start, speed: speed)
        return NestedMixStrip(source, entry, requireSoloBus: requireSoloBus)
    }

    /// A track routed through a soloed bus remains audible when another
    /// track is soloed. Its other paths must still be filtered individually.
    func hasSoloBus(on id: UUID) -> Bool {
        guard let entry = mixStore?.track(id), mixStore?.submixes.contains(where: \.solo) == true else { return false }
        return submixChain(from: entry.output).contains(where: \.solo) ||
            entry.sends.contains { $0.level > 0 && submixChain(from: $0.submix).contains(where: \.solo) }
    }

    /// A send branches once. Inner sends pass through enclosing faders but
    /// don't create sends of sends. Each shared bus and master runs once.
    func nestedPaths(_ strips: [NestedMixStrip], requireSolo: Bool, master: MixStage) -> [MixPath] {
        var result: [MixPath] = []
        func append(send: AudioSend? = nil, from: Int? = nil) {
            var stages: [MixStage] = []
            var solo = !requireSolo
            // A shared final limiter must follow every upstream effect and
            // fader, even when several inner strips use the same output bus.
            var chains: [[Submix]] = []
            var last: [UUID: Int] = [:]
            for (index, input) in strips.enumerated() {
                let output = index == from ? send?.submix : input.strip.output
                let chain = submixChain(from: output)
                guard !input.requireSoloBus || chain.contains(where: \.solo) else { return }
                for bus in chain { last[bus.id] = index }
                chains.append(chain)
            }
            for (index, input) in strips.enumerated() {
                let branch = index == from ? send : nil
                let stage = input.stage(beforeFader: branch?.preFader == true,
                                        metered: index == strips.count - 1 && branch == nil)
                guard stage.audibleGain > 0 else { return }
                stages.append(stage)
                if let branch {
                    let level = Mixer.clamp(branch.level)
                    guard level > 0, submix(branch.submix) != nil else { return }
                    stages.append(MixStage(role: .send(branch.id), gain: level))
                }
                for bus in chains[index] where last[bus.id] == index {
                    guard !bus.muted else { return }
                    let stage = MixStage(role: .strip(.submix(bus.id)), effects: bus.effects.filter(\.enabled),
                                         gain: Mixer.clamp(bus.volume), pan: Self.clampPan(bus.pan), metered: true,
                                         gainKeyframes: bus.volumeKeyframes, panKeyframes: bus.panKeyframes)
                    guard stage.audibleGain > 0 else { return }
                    stages.append(stage)
                    solo = solo || bus.solo
                }
            }
            guard solo, master.audibleGain > 0 else { return }
            stages.append(master)
            result.append(MixPath(send: send?.id, stages: stages))
        }
        append()
        for (index, input) in strips.enumerated() {
            for send in input.strip.sends { append(send: send, from: index) }
        }
        return result
    }
}

private extension TrackMix {
    mutating func moveKeys(from origin: Time, to start: Time, speed: Double) {
        guard origin != start || speed != 1 else { return }
        func map(_ keys: [Keyframe]) -> [Keyframe] {
            var result: [Keyframe] = []
            result.reserveCapacity(keys.count)
            for var key in keys {
                let offset = key.time - origin
                key.time = start + (speed == 1 ? offset : offset.scaled(by: 1 / speed))
                if speed != 1, var curve = key.temporal {
                    curve.inHandle.speed *= speed
                    curve.outHandle.speed *= speed
                    key.temporal = curve
                }
                if result.last?.time == key.time { result.removeLast() }
                result.append(key)
            }
            return result
        }
        volumeKeyframes = map(volumeKeyframes)
        panKeyframes = map(panKeyframes)
        for i in effects.indices {
            effects[i].parameters = effects[i].parameters.mapValues { parameter in
                Animatable(value: parameter.value, keyframes: map(parameter.keyframes))
            }
        }
    }
}
