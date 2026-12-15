import Foundation

// Edits for the creative look and the grade. Each refuses a clip on a locked track. Everything else in
// `clip.color` (the basic correction, curves, wheels, secondary) can also go through `adjust`, which keeps values
// in range.
extension Project {
    private func unlockedClip(_ clipID: UUID) throws -> (track: Int, clip: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        return at
    }

    /// Gives a clip a creative look (nil takes it away). Its intensity is the reference's, 0…1.
    public mutating func setLUT(_ lut: LUTReference?, of clipID: UUID) throws {
        let at = try unlockedClip(clipID)
        guard lut.map({ !$0.id.isEmpty && $0.intensity.isFinite }) ?? true else { throw EditError.outOfRange }
        tracks[at.track].clips[at.clip].color.lut = lut?.clamped()
    }

    /// Sets the look's intensity. Without keyframes it sets the value; with keyframes it sets (adds or replaces)
    /// the keyframe at `time` (a timeline time inside the clip).
    public mutating func setLUTIntensity(_ value: Double, of clipID: UUID, at time: Time?) throws {
        let at = try unlockedClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var lut = clip.color.lut, value.isFinite else { throw EditError.outOfRange }
        let v = min(max(value, 0), 1)
        if lut.intensityKeyframes.isEmpty {
            lut.intensity = v
        } else {
            guard let time else { throw EditError.outOfRange }
            lut.intensityKeyframes.set(at: try keyframeTime(clip, time), value: v, easing: nil,
                                       tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        }
        tracks[at.track].clips[at.clip].color.lut = lut
    }

    /// Turns animation of the look's intensity on (a first keyframe at `time` with its value now) or off (it keeps
    /// the value it has at `time`).
    public mutating func setLUTIntensityKeyframing(_ on: Bool, of clipID: UUID, at time: Time) throws {
        let at = try unlockedClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var lut = clip.color.lut else { throw EditError.outOfRange }
        guard on != !lut.intensityKeyframes.isEmpty else { return }
        if on {
            lut.intensityKeyframes = [Keyframe(time: try keyframeTime(clip, time), value: lut.intensity)]
        } else {
            let t = settings.frameRate.snap(time).clamped(clip.start, clip.end)
            lut.intensity = lut.intensity(at: clip.sourceTime(at: t))
            lut.intensityKeyframes = []
        }
        tracks[at.track].clips[at.clip].color.lut = lut
    }

    /// Changes how the look's intensity goes on from its keyframe at a timeline time, keeping its value. Nothing
    /// happens when there is no keyframe there.
    public mutating func setLUTIntensityKeyframeEasing(_ easing: Easing, of clipID: UUID, at time: Time) throws {
        let at = try unlockedClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var lut = clip.color.lut else { return }
        lut.intensityKeyframes.setEasing(easing, at: clip.sourceTime(at: settings.frameRate.snap(time)),
                                         tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        tracks[at.track].clips[at.clip].color.lut = lut
    }

    /// Removes the look's intensity keyframe at a timeline time (if there is one there).
    public mutating func removeLUTIntensityKeyframe(of clipID: UUID, at time: Time) throws {
        let at = try unlockedClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var lut = clip.color.lut else { return }
        lut.intensityKeyframes.remove(at: clip.sourceTime(at: settings.frameRate.snap(time)),
                                      tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        tracks[at.track].clips[at.clip].color.lut = lut
    }

    /// Replaces a clip's grade (kept in range).
    public mutating func setGrade(_ grade: ColorGrade, of clipID: UUID) throws {
        let at = try unlockedClip(clipID)
        tracks[at.track].clips[at.clip].color.grade = grade.clamped()
    }

    /// Applies what "Auto" found: exposure is set, the gain and lift wheels' colour (not their luma) are replaced.
    public mutating func applyAutoColor(_ result: AutoColorResult, to clipID: UUID) throws {
        let at = try unlockedClip(clipID)
        var color = tracks[at.track].clips[at.clip].color
        color.exposure = result.exposure
        color.grade.gain = ColorWheel(red: result.gain.red, green: result.gain.green, blue: result.gain.blue,
                                      luma: color.grade.gain.luma)
        color.grade.lift = ColorWheel(red: result.lift.red, green: result.lift.green, blue: result.lift.blue,
                                      luma: color.grade.lift.luma)
        tracks[at.track].clips[at.clip].color = color.clamped()
    }

    /// Sets (or with nil removes) a clip's colour match.
    public mutating func setColorMatch(_ match: ColorMatch?, of clipID: UUID) throws {
        let at = try unlockedClip(clipID)
        tracks[at.track].clips[at.clip].color.grade.match = match?.clamped()
    }

    /// The clips that use a look, by its id (to warn before an imported table is deleted).
    public func clipsUsingLUT(_ id: String) -> [UUID] {
        tracks.flatMap(\.clips).filter { $0.color.lut?.id == id }.map(\.id)
    }
}
