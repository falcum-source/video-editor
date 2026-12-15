import EditorCore
import Foundation

// The audio track mixer past the faders: track, submix and master effects, submixes, outputs and sends
// (Core: MixRouting.swift; docs/effects-and-keyframes.md, "Track effects, submixes and sends"). One undo step
// each; wrap a slider or knob in beginDrag/endDrag. Read the routing from `project.mix`, `project.trackMix(_:)`,
// `project.mixEffects(_:)`; the strip meters from `audioMeters.level(of:)`.

extension EditorModel {
    // MARK: Submixes

    /// A new submix at the end of the mixer, going to the master. nil when it couldn't be added.
    @discardableResult
    func addSubmix(name: String? = nil) -> Submix? {
        var made: Submix?
        _ = edit("Add submix") { made = $0.addSubmix(name: name) }
        return made
    }

    @discardableResult
    func removeSubmix(_ id: UUID) -> Bool { edit("Remove submix") { try $0.removeSubmix(id) } }

    @discardableResult
    func renameSubmix(_ id: UUID, to name: String) -> Bool { edit("Rename submix") { try $0.renameSubmix(id, to: name) } }

    @discardableResult
    func moveSubmix(_ id: UUID, to index: Int) -> Bool { edit("Move submix") { try $0.moveSubmix(id, to: index) } }

    @discardableResult
    func setSubmixVolume(_ id: UUID, _ volume: Double) -> Bool {
        edit("Submix volume") { try $0.setSubmixVolume(id, to: volume) }
    }

    @discardableResult
    func setSubmixPan(_ id: UUID, _ pan: Double) -> Bool { edit("Pan") { try $0.setSubmixPan(id, to: pan) } }

    @discardableResult
    func setSubmixMuted(_ id: UUID, _ muted: Bool) -> Bool {
        edit(muted ? "Mute submix" : "Unmute submix") { try $0.setSubmixMuted(id, muted) }
    }

    @discardableResult
    func setSubmixSolo(_ id: UUID, _ solo: Bool, exclusive: Bool = false) -> Bool {
        edit(solo ? "Solo submix" : "Unsolo submix") { try $0.setSubmixSolo(id, solo, exclusive: exclusive) }
    }

    /// nil: the master. False (with nothing changed) for a loop.
    @discardableResult
    func setSubmixOutput(_ id: UUID, to output: UUID?) -> Bool {
        edit("Submix output") { try $0.setSubmixOutput(id, to: output) }
    }

    // MARK: Track outputs and sends

    /// nil: the master.
    @discardableResult
    func setTrackOutput(_ trackID: UUID, to output: UUID?) -> Bool {
        edit("Track output") { try $0.setTrackOutput(trackID, to: output) }
    }

    @discardableResult
    func addSend(from trackID: UUID, to submixID: UUID, level: Double = 1, preFader: Bool = false) -> AudioSend? {
        var made: AudioSend?
        _ = edit("Add send") { made = try $0.addSend(from: trackID, to: submixID, level: level, preFader: preFader) }
        return made
    }

    @discardableResult
    func removeSend(_ sendID: UUID, from trackID: UUID) -> Bool {
        edit("Remove send") { try $0.removeSend(sendID, from: trackID) }
    }

    @discardableResult
    func setSendLevel(_ sendID: UUID, of trackID: UUID, _ level: Double) -> Bool {
        edit("Send level") { try $0.setSendLevel(sendID, of: trackID, to: level) }
    }

    @discardableResult
    func setSendPreFader(_ sendID: UUID, of trackID: UUID, _ preFader: Bool) -> Bool {
        edit(preFader ? "Pre-fader send" : "Post-fader send") { try $0.setSendPreFader(sendID, of: trackID, preFader) }
    }

    // MARK: Strip effects (track, submix, master). Keyframe times are timeline times (the playhead).

    @discardableResult
    func addMixEffect(_ kind: AudioEffectKind, to strip: MixStrip) -> AudioEffect? {
        var made: AudioEffect?
        _ = edit("Add \(kind.title)") { made = try $0.addMixEffect(kind, to: strip) }
        return made
    }

    @discardableResult
    func removeMixEffect(_ effectID: UUID, from strip: MixStrip) -> Bool {
        edit("Remove effect") { try $0.removeMixEffect(effectID, from: strip) }
    }

    @discardableResult
    func moveMixEffect(_ effectID: UUID, in strip: MixStrip, to index: Int) -> Bool {
        edit("Move effect") { try $0.moveMixEffect(effectID, in: strip, to: index) }
    }

    /// Off: bypassed.
    @discardableResult
    func setMixEffectEnabled(_ effectID: UUID, in strip: MixStrip, _ enabled: Bool) -> Bool {
        edit(enabled ? "Turn on effect" : "Bypass effect") { try $0.setMixEffectEnabled(effectID, in: strip, enabled) }
    }

    /// With keyframes: sets the keyframe at `time` (default: the playhead).
    @discardableResult
    func setMixEffectParameter(_ key: String, of effectID: UUID, in strip: MixStrip, to value: Double,
                               at time: Time? = nil) -> Bool {
        let at = time ?? player.time
        return edit("Effect setting") { try $0.setMixEffectParameter(key, of: effectID, in: strip, to: value, at: at) }
    }

    @discardableResult
    func setMixEffectKeyframing(_ on: Bool, parameter key: String, of effectID: UUID, in strip: MixStrip,
                                at time: Time? = nil) -> Bool {
        let at = time ?? player.time
        return edit(on ? "Animate setting" : "Stop animating") {
            try $0.setMixEffectKeyframing(on, parameter: key, of: effectID, in: strip, at: at)
        }
    }

    @discardableResult
    func setMixEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID, in strip: MixStrip,
                                    at time: Time? = nil) -> Bool {
        let at = time ?? player.time
        return edit("Keyframe easing") {
            try $0.setMixEffectKeyframeEasing(easing, parameter: key, of: effectID, in: strip, at: at)
        }
    }

    @discardableResult
    func removeMixEffectKeyframe(parameter key: String, of effectID: UUID, in strip: MixStrip,
                                 at time: Time? = nil) -> Bool {
        let at = time ?? player.time
        return edit("Remove keyframe") { try $0.removeMixEffectKeyframe(parameter: key, of: effectID, in: strip, at: at) }
    }
}
