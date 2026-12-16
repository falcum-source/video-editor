import Foundation

/// Two serial strips can do more than one flat timeline track. In this
/// case leave the whole placement intact, including its linked picture.
public struct NestedMixConflict: Error, Equatable, Sendable {}

/// The strip a restored lane must hear. Moving a clip back onto a free
/// track is only safe if its routing, automation and mute state still fit.
struct UnnestMix {
    let strip: TrackMix
    let volume: Double
    let pan: Double
    let muted: Bool
    let solo: Bool

    func matches(_ lane: Track, entry: TrackMix) -> Bool {
        guard muted == lane.muted, solo == lane.solo, volume == lane.volume, pan == lane.pan,
              strip.effects.count == entry.effects.count, strip.sends.count == entry.sends.count else { return false }
        // A copied strip gets new IDs. Its sound, including the order of
        // the effects and the destination of every send, must be the same.
        var copy = strip
        copy.trackID = entry.trackID
        for i in copy.effects.indices { copy.effects[i].id = entry.effects[i].id }
        for i in copy.sends.indices { copy.sends[i].id = entry.sends[i].id }
        return copy == entry
    }
}

extension Project {
    func restoredMix(source: Track, placement: Clip, on host: Track, localSolo: Bool) throws -> UnnestMix {
        let hostMix = trackMix(host.id)
        let needsBus = localSolo && !source.solo
        let muted = source.muted || host.muted || (needsBus && !hasSoloBus(on: source.id))
        // A local solo may suppress a sibling, but must never solo a new
        // track across the entire project. Soloed buses still pass audio.
        let solo = host.solo && !needsBus
        guard let inner = nestedStrip(source, placedBy: placement, requireSoloBus: needsBus) else {
            return UnnestMix(strip: hostMix, volume: host.volume, pan: host.pan, muted: muted, solo: solo)
        }
        if hostMix.isDefault && host.volume == 1 && host.pan == 0 {
            return UnnestMix(strip: inner.strip, volume: inner.gain, pan: inner.pan, muted: muted, solo: solo)
        }
        // Fold two static faders only when no pre-fader branch, pan,
        // automation or intermediate processing could hear the difference.
        guard inner.strip.isDefault, hostMix.effects.isEmpty,
              !hostMix.sends.contains(where: \.preFader), hostMix.volumeKeyframes.isEmpty,
              hostMix.panKeyframes.isEmpty, inner.pan == 0 || host.pan == 0,
              Mixer.volumeRange.contains(host.volume * inner.gain) else { throw NestedMixConflict() }
        return UnnestMix(strip: hostMix, volume: host.volume * inner.gain,
                         pan: inner.pan == 0 ? host.pan : inner.pan, muted: muted, solo: solo)
    }

    mutating func restoredLane(for track: Track, mix: UnnestMix?, hidden: Bool, preferring: [UUID],
                               avoiding used: Set<UUID>) -> Int {
        var avoid = used
        for candidate in tracks where candidate.kind == track.kind {
            if candidate.hidden != hidden || mix?.matches(candidate, entry: trackMix(candidate.id)) == false {
                avoid.insert(candidate.id)
            }
        }
        let oldCount = tracks.count
        let t = freeTrack(track.kind, over: track.clips.map(\.range), preferring: preferring, avoiding: avoid)
        // Never change a strip that might also control unrelated media,
        // including an earlier placement of this same sequence.
        guard tracks.count > oldCount else { return t }
        tracks[t].hidden = hidden
        if let mix {
            let id = tracks[t].id
            tracks[t].muted = mix.muted
            tracks[t].solo = mix.solo
            tracks[t].volume = mix.volume
            tracks[t].pan = mix.pan
            if !mix.strip.isDefault {
                mixStore?.tracks.append(mix.strip.copied(to: id))
            }
        }
        return t
    }
}

extension TrackMix {
    func copied(to destination: UUID) -> TrackMix {
        var copy = self
        copy.trackID = destination
        copy.meterTrack = nil
        for i in copy.effects.indices { copy.effects[i].id = .derived(destination, effects[i].id) }
        for i in copy.sends.indices { copy.sends[i].id = .derived(destination, sends[i].id) }
        return copy
    }
}
