import Foundation
import EditorCore

private extension AudioEffect {
    /// Skip permanently dry processors, which can reserve delay lines
    /// or introduce a whole FFT window of latency. Keep the processor for
    /// automation so a change through zero never moves the audio clock.
    var needsProcessing: Bool {
        guard enabled else { return false }
        let key: String
        switch kind {
        case .enhanceVoice: key = "strength"
        case .denoise, .mood: key = "amount"
        default: return true
        }
        guard let setting = parameters[key] else { return true }
        guard !setting.keyframes.isEmpty else { return setting.value != 0 }
        // Once keyed, the fallback value is unused. Two zero keys can still
        // rise between their endpoints if a graph handle has a nonzero slope.
        let keys = setting.keyframes
        for i in keys.indices {
            if keys[i].value != 0 { return true }
            guard i > 0, let a = keys[i - 1].temporal, let b = keys[i].temporal, a.outgoing != .hold else { continue }
            if a.outgoing == .bezier, a.outHandle.speed != 0, a.outHandle.influence != 0 { return true }
            if b.incoming == .bezier, b.inHandle.speed != 0, b.inHandle.influence != 0 { return true }
        }
        return false
    }
}

/// What one audio lane of the composition plays, for its effects tap: where each clip with audio effects sounds on
/// the lane and the effects it has, then the mixer stages the whole lane goes through (the track's effects, fader
/// and pan, a send's level, submixes, the master: `Project.mixPaths`). Made with the composition and never changed,
/// so the audio thread can read it without locks.
struct AudioLaneProgram: Sendable {
    struct Piece: Sendable {
        /// Where the clip sounds on the lane: the clip plus what it plays past its edges during transitions.
        var range: TimeRange
        let stream: Int
        /// The clip, for its timing (speed, ramp, reverse: `Clip.sourceTime(at:)`).
        var clip: Clip
        /// The clip's switched-on audio effects, in order.
        let effects: [AudioEffect]
        /// Gain past what the mix's volume ramps can give (they stop at 1): the clip's loudest point over 1, times
        /// its track's fader and the master (`CompositionBuilder`). 1 for none.
        var boost: Float = 1
        var envelope: [LoudnessPoint] = []
        /// Only `range` plays on this lane. Keep the entire word's clock so a
        /// split or trim inside it cannot fade the original speech back in or
        /// restart the replacement from its first sample.
        var censors: [(range: TimeRange, word: TimeRange, edit: WordCensor, samples: [Float])] = []
        let censorEndsOrdered: Bool

        /// Jump past completed words, including on the first block after a seek.
        /// An old file with one edit inside another still needs the full scan.
        func firstCensor(at time: Time) -> Int {
            guard censorEndsOrdered else { return 0 }
            var low = 0, high = censors.count
            while low < high {
                let mid = (low + high) / 2
                if censors[mid].range.end <= time { low = mid + 1 } else { high = mid }
            }
            return low
        }

        /// Begin on the ramp containing the first sample. The rest of the
        /// block can still cross several points in a fade or transition.
        func envelopePoint(at time: Time) -> Int {
            var low = 0, high = envelope.count
            while low + 1 < high {
                let mid = (low + high) / 2
                if envelope[mid].time <= time { low = mid } else { high = mid }
            }
            return low
        }

        private func sameRecording(as next: Piece, allowGainChange: Bool = false) -> Bool {
            let b = next.clip
            guard range.end == next.range.start, range == clip.range, next.range == b.range,
                  stream == next.stream, clip.mediaID == b.mediaID, clip.audioStreamIndex == b.audioStreamIndex,
                  clip.isEnabled, b.isEnabled, !clip.muted, !b.muted,
                  !clip.isRemapped, !b.isRemapped, clip.speed == 1, b.speed == 1, clip.sourceRange.end == b.sourceStart,
                  clip.fadeOut == .zero, b.fadeIn == .zero, b.transitionIn == nil,
                  censors.isEmpty, next.censors.isEmpty else { return false }
            if clip.volume == b.volume, clip.keyframes.volume == b.keyframes.volume, boost == next.boost { return true }
            // Both the volume ramp and any gain above unity precede the repair.
            // Keep each piece's gain, but don't lose a window of speech at the edit.
            return allowGainChange && clip.volume > 0 && b.volume > 0 && boost > 0 && next.boost > 0
                && clip.keyframes.volume.isEmpty && b.keyframes.volume.isEmpty
        }

        // Keep the repair window or mood glide through a control edit, along
        // with any unchanged filters around it. Each piece still configures
        // its own settings. A new recording, profile or preset starts fresh.
        func continuousPrefix(into next: Piece) -> Int {
            guard !effects.isEmpty, !next.effects.isEmpty,
                  sameRecording(as: next, allowGainChange: true) else { return 0 }
            var count = 0
            for i in 0..<min(effects.count, next.effects.count) {
                let a = effects[i], b = next.effects[i]
                guard a.kind == b.kind else { break }
                switch a.kind {
                case .enhanceVoice, .denoise:
                    guard a.voiceMic == b.voiceMic, a.noiseProfile == b.noiseProfile else { return 0 }
                case .mood:
                    guard a.mood == b.mood else { return count }
                default:
                    var other = b
                    other.id = a.id
                    guard a == other else { return count }
                    // Only retain a chain if it reaches a repair or mood.
                    if count == 0 { continue }
                }
                count = i + 1
            }
            return count
        }

        /// A plain split renews effect IDs. Merge only identical processing.
        func continues(with next: Piece) -> Bool {
            guard sameRecording(as: next), effects.count == next.effects.count,
                  effects.contains(where: { [.enhanceVoice, .denoise, .mood, .delay, .reverb, .pitch].contains($0.kind) }) else { return false }
            for (a, effect) in zip(effects, next.effects) {
                var other = effect
                other.id = a.id
                if a != other { return false }
            }
            return true
        }

        /// The clip's source time at a timeline time (keyframes are in source time).
        func sourceTime(at time: Time) -> Time { clip.sourceTime(at: time) }
    }

    /// One `MixStage` of the lane's path: its switched-on effects (keyframes in timeline time), gain, pan on the
    /// first two channels, then its strip's meter.
    struct Stage: Sendable {
        let effects: [AudioEffect]
        let gain: Float
        let pan: Double
        /// The strip's slot in `meters` (track and submix strips during playback); nil: not metered here.
        var meterSlot: AudioMeterBus.Slot? = nil

        var gainAutomation: Animatable? = nil
        var panAutomation: Animatable? = nil
        var liveStrip: MixStrip? = nil

        var doesSomething: Bool {
            effects.contains(where: \.needsProcessing) || gain != 1 || pan != 0 || meterSlot != nil || gainAutomation != nil || panAutomation != nil
        }
    }

    /// In time order, never overlapping.
    private(set) var pieces: [Piece] = []
    /// After the clips' effects, in order, over the whole lane.
    var stages: [Stage] = []
    /// Where the lane's levels go for the meters (`AudioMeterBus`), during playback.
    var meters: AudioMeterBus? = nil
    /// The master meter's slot (the lane's level after everything, with its loudness).
    var meterSlot: AudioMeterBus.Slot? = nil

    var isEmpty: Bool { pieces.isEmpty }
    /// Whether the lane needs an effects tap at all: effects, gain over 1, a mixer stage that does something, or
    /// meters.
    var needsTap: Bool {
        !pieces.isEmpty || stages.contains(where: \.doesSomething) || (meters != nil && meterSlot != nil)
    }

    /// Both sides of a crossfade can play the same recording. After a split
    /// a newly reviewed word belongs to just one side, but the opposite
    /// lane can also play it in the handle outside its visible cut.
    mutating func add(_ clip: Clip, boost: Double, stream: Int, into: PlayedTransition?, outOf: PlayedTransition?,
                      envelope: [LoudnessPoint]? = nil, ramp: AudioRampMap? = nil) {
        add(clip, before: into.map { clip.start - $0.window.start } ?? .zero,
            after: outOf.map { $0.window.end - clip.end } ?? .zero, boost: boost, stream: stream,
            rise: into?.window, fall: outOf?.window, previous: into?.outgoing, next: outOf?.incoming,
            envelope: envelope, ramp: ramp)
    }

    /// Adds a clip placed on the lane, if it has audio effects that are on. `before` and `after` are how far it
    /// sounds past its start and end for transitions.
    mutating func add(_ clip: Clip, before: Time = .zero, after: Time = .zero, boost: Double = 1, stream: Int = 0,
                      rise: TimeRange? = nil, fall: TimeRange? = nil, previous: Clip? = nil, next: Clip? = nil,
                      envelope: [LoudnessPoint]? = nil, ramp: AudioRampMap? = nil) {
        let effects = clip.audioEffects.filter(\.needsProcessing)
        let boost = boost.isFinite ? Float(max(boost, 0)) : 1
        let range = TimeRange(start: clip.start - before, end: clip.end + after)
        guard !range.isEmpty else { return }
        typealias Replacement = (range: TimeRange, word: TimeRange, edit: WordCensor, samples: [Float])
        var censors: [Replacement] = []
        func protect(_ source: Clip?, over span: TimeRange) {
            guard let source, source.mediaID == clip.mediaID, !span.isEmpty, !clip.freeze else { return }
            let existing = censors
            for edit in source.censors ?? [] where edit.stream == stream {
                let a = ramp?.timelineTime(atSource: edit.source.start) ?? clip.timelineTime(atSource: edit.source.start)
                let b = ramp?.timelineTime(atSource: edit.source.end) ?? clip.timelineTime(atSource: edit.source.end)
                let word = TimeRange(start: min(a, b), end: max(a, b))
                var start = max(span.start, word.start)
                let end = min(span.end, word.end)
                guard start < end else { continue }
                // Local replacements take precedence. A split made after
                // censoring already copied the same edit to both sides.
                func append(until stop: Time) {
                    guard start < stop else { return }
                    censors.append((TimeRange(start: start, end: stop), word, edit, edit.decoded()))
                }
                for prior in existing where prior.range.end > start && prior.range.start < end {
                    append(until: prior.range.start)
                    start = max(start, prior.range.end)
                }
                append(until: end)
            }
            censors.sort { $0.range.start < $1.range.start }
        }
        protect(clip, over: range)
        protect(previous, over: TimeRange(start: range.start, end: clip.start))
        protect(next, over: TimeRange(start: clip.end, end: range.end))
        guard !effects.isEmpty || boost != 1 || !censors.isEmpty else { return }
        let ordered = censors.indices.dropFirst().allSatisfy { censors[$0 - 1].range.end <= censors[$0].range.end }
        let piece = Piece(range: range, stream: stream, clip: clip, effects: effects, boost: boost,
                          envelope: censors.isEmpty ? [] : (envelope ?? clip.loudness(rise: rise, fall: fall)),
                          censors: censors, censorEndsOrdered: ordered)
        if let last = pieces.indices.last, pieces[last].continues(with: piece) {
            pieces[last].range.duration += clip.duration
            pieces[last].clip.duration += clip.duration
            pieces[last].clip.fadeOut = clip.fadeOut
            return
        }
        // The composition builder normally visits clips in playback order.
        let outOfOrder = pieces.last.map { $0.range.start > range.start } ?? false
        pieces.append(piece)
        if outOfOrder { pieces.sort { $0.range.start < $1.range.start } }
    }
}

/// Runs a lane's program on its sound: for each stretch of samples, the effects of the clip playing then. Owns the
/// state of every clip's effects, made in `init` (off the audio thread); `render` and `reset` never allocate.
final class AudioLaneRenderer {
    let program: AudioLaneProgram
    let format: AudioFormat
    private let chains: [[AudioEffectUnit]]
    private let continuousPrefixes: [Int]
    private var activePiece: Int?
    /// Each mixer stage's effects.
    private let stageChains: [[AudioEffectUnit]]
    private var previousTouch: MixerMonitor.Value?
    private var touchRamps: [TouchRamp?]
    /// Each stage's pan as left and right gains; nil when centred.
    private let stagePans: [(left: Float, right: Float)?]
    /// Pointers into the caller's channels, moved along for each stretch.
    private let stretch: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let keyed: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    init(_ program: AudioLaneProgram, format: AudioFormat) {
        self.program = program
        self.format = format
        // A crossfade spans different lanes. Keep their buffers separate,
        // along with every mixer insert that can play across a cut.
        var pool = AudioEffectUnit.ClipPool(format)
        var prepared: [[AudioEffectUnit]] = []
        var prefixes: [Int] = []
        for (i, piece) in program.pieces.enumerated() {
            let count = i > 0 ? program.pieces[i - 1].continuousPrefix(into: piece) : 0
            let previous = prepared.last ?? []
            prepared.append(pool.chain(piece.effects, continuing: previous.prefix(count)))
            prefixes.append(count)
        }
        continuousPrefixes = prefixes
        chains = prepared
        stageChains = program.stages.map { stage in
            stage.effects.filter(\.needsProcessing).map { pool.independentUnit($0) }
        }
        touchRamps = Array(repeating: nil, count: program.stages.count)
        stagePans = program.stages.map { stage -> (left: Float, right: Float)? in
            guard stage.pan != 0 else { return nil }
            let g = Mixer.panGains(stage.pan)
            return (Float(g.left), Float(g.right))
        }
        stretch = .allocate(capacity: AudioFormat.maxChannels)
        keyed = .allocate(capacity: AudioFormat.maxChannels)
    }

    deinit { stretch.deallocate(); keyed.deallocate() }

    /// Forgets all sound held in the effects (echoes, reverb tails, compressor levels): after a seek.
    func reset() {
        previousTouch = nil
        for i in touchRamps.indices { touchRamps[i] = nil }
        activePiece = nil
        // Reset clip effects only when their next piece actually plays.
        // Scrubbing a long edit should cost the same as seeking a single clip.
        for chain in stageChains { for unit in chain { unit.reset() } }
    }

    /// Processes `frames` samples of `count` channels in place. The first sample is at `start` on the lane's
    /// timeline and each next one `flicksPerSample` later. First each clip's own effects (samples where no clip
    /// with effects plays are left as they are), then the mixer stages over everything.
    func render(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int, start: Time,
                flicksPerSample: Double) {
        let count = min(count, format.channels, AudioFormat.maxChannels)
        guard count > 0, frames > 0, flicksPerSample > 0 else { return }
        renderClips(channels, count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
        renderStages(channels, count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
    }

    /// A short move can begin and end in the same tap buffer. Split just
    /// that effect at the first sample across each key, without resetting
    /// its filters or changing the buffer boundaries of neighbouring effects.
    private func renderEffect(_ unit: AudioEffectUnit, _ channels: UnsafePointer<UnsafeMutablePointer<Float>>,
                              count: Int, frames: Int, first: Time, clock: (Int) -> Time) {
        guard unit.hasAutomation, frames > 1 else {
            unit.run(at: first, channels, count: count, frames: frames)
            return
        }
        let last = clock(frames - 1)
        var offset = 0, time = first
        while offset < frames {
            var stop = frames
            if let key = unit.nextKey(from: time, through: last) {
                // Use the same rounded clock as the tap, including speed ramps.
                var low = offset + 1, high = frames - 1
                while low < high {
                    let mid = (low + high) / 2
                    if time < last ? clock(mid) < key : clock(mid) >= key { low = mid + 1 } else { high = mid }
                }
                stop = low
            }
            for c in 0..<count { keyed[c] = channels[c] + offset }
            unit.run(at: time, keyed, count: count, frames: stop - offset)
            offset = stop
            if offset < frames { time = clock(offset) }
        }
    }

    /// The mixer stages, in order: effects, gain, pan, then the strip's meter (as `MixPath.render`).
    private func renderStages(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
                              start: Time, flicksPerSample: Double) {
        let stages = program.stages
        let current = program.meters?.monitor.read(previous: previousTouch)
        defer { previousTouch = current }
        for s in stages.indices {
            for unit in stageChains[s] {
                renderEffect(unit, channels, count: count, frames: frames, first: start) { sample in
                    start + Time(flicks: Int64((Double(sample) * flicksPerSample).rounded()))
                }
            }
            let stage = stages[s]
            if let strip = stage.liveStrip, current?.strip == strip || previousTouch?.strip == strip || touchRamps[s] != nil {
                renderTouch(stage, at: s, from: previousTouch?.strip == strip ? previousTouch : nil,
                            to: current?.strip == strip ? current : nil, channels: channels,
                            count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
            } else {
                renderFader(stage, pan: stagePans[s], channels: channels, count: count, frames: frames,
                            start: start, flicksPerSample: flicksPerSample)
            }
            if let slot = stages[s].meterSlot, let meters = program.meters {
                meters.add(slot: slot, channels: channels, count: count, frames: frames, momentaryPower: 0)
            }
        }
    }

    /// The start of an unfinished Touch move. Static strips fade the final
    /// channel levels. With automation, keep the share of the stored curve
    /// separate so it can still move through a second Touch or cancellation.
    private struct TouchRamp {
        var elapsed = 0
        var gain: Double
        var pan: Double
        var storedGain = 0.0, storedPan = 0.0
        var left: Float = 0, right: Float = 0

        init(_ value: MixerMonitor.Value?, _ stage: AudioLaneProgram.Stage) {
            gain = value?.gain ?? Double(stage.gain)
            pan = value?.pan ?? stage.pan
            if stage.gainAutomation == nil, stage.panAutomation == nil {
                let balance = Mixer.panGains(pan)
                left = Float(gain) * Float(balance.left)
                right = Float(gain) * Float(balance.right)
            } else {
                if value?.gain == nil { gain = 0; storedGain = 1 }
                if value?.pan == nil { pan = 0; storedPan = 1 }
            }
        }

        func level(channel: Int, count: Int) -> Float {
            if count < 2 || channel > 1 { return Float(gain) }
            return channel == 0 ? left : right
        }

        /// A new gesture arrived before the old one finished. Resume from
        /// the level reached, including any previous return to automation.
        mutating func interrupt(toward target: Self, length: Int) {
            let t = Double(elapsed) / Double(length)
            gain += (target.gain - gain) * t
            pan += (target.pan - pan) * t
            storedGain += (target.storedGain - storedGain) * t
            storedPan += (target.storedPan - storedPan) * t
            left += (target.left - left) * Float(t)
            right += (target.right - right) * Float(t)
            elapsed = 0
        }
    }

    /// A 2 ms fade is measured in samples. Short or partial callbacks
    /// continue the same move, including a return to the stored curve.
    private func renderTouch(_ stage: AudioLaneProgram.Stage, at index: Int,
                             from old: MixerMonitor.Value?, to new: MixerMonitor.Value?,
                             channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
                             start: Time, flicksPerSample: Double) {
        let changed = old?.parameter != new?.parameter || old?.amount != new?.amount
        if !changed, touchRamps[index] == nil, let new {
            if stage.gainAutomation == nil, stage.panAutomation == nil {
                let held = TouchRamp(new, stage)
                for c in 0..<count {
                    let level = held.level(channel: c, count: count)
                    if level != 1 { VectorOps.scale(channels[c], level, frames) }
                }
                return
            }
            let held = AudioLaneProgram.Stage(effects: [], gain: Float(new.gain ?? Double(stage.gain)),
                                              pan: new.pan ?? stage.pan,
                                              gainAutomation: new.gain == nil ? stage.gainAutomation : nil,
                                              panAutomation: new.pan == nil ? stage.panAutomation : nil)
            let balance = Mixer.panGains(held.pan)
            renderFader(held, pan: (Float(balance.left), Float(balance.right)), channels: channels,
                        count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
            return
        }
        let length = max(1, Int(format.sampleRate * 0.002))
        var ramp = touchRamps[index] ?? TouchRamp(old, stage)
        if changed, ramp.elapsed > 0 { ramp.interrupt(toward: TouchRamp(old, stage), length: length) }
        let offset = ramp.elapsed
        ramp.elapsed += frames
        touchRamps[index] = ramp.elapsed < length ? ramp : nil

        if stage.gainAutomation == nil, stage.panAutomation == nil {
            let target = TouchRamp(new, stage)
            for c in 0..<count {
                let a = ramp.level(channel: c, count: count)
                let b = target.level(channel: c, count: count)
                let n = a == b ? 0 : min(frames, length - offset)
                for i in 0..<n {
                    channels[c][i] *= a + (b - a) * Float(offset + i + 1) / Float(length)
                }
                if b != 1, frames > n { VectorOps.scale(channels[c] + n, b, frames - n) }
            }
            return
        }
        var gainCurve = stage.gainAutomation.map(MixCursor.init)
        var panCurve = stage.panAutomation.map(MixCursor.init)
        for i in 0..<frames {
            let t = start.flicks + Int64((Double(i) * flicksPerSample).rounded())
            let fraction = min(1, Double(offset + i + 1) / Double(length))
            let storedGain = gainCurve?.value(at: t) ?? Double(stage.gain)
            let a = ramp.gain + ramp.storedGain * storedGain
            let b = new?.gain ?? storedGain
            let gain = Float(a + (b - a) * fraction)
            for c in 0..<count { channels[c][i] *= gain }
            if count >= 2 {
                let storedPan = panCurve?.value(at: t) ?? stage.pan
                let fromPan = ramp.pan + ramp.storedPan * storedPan
                let toPan = new?.pan ?? storedPan
                let pan = Mixer.panGains(fromPan + (toPan - fromPan) * fraction)
                channels[0][i] *= Float(pan.left)
                channels[1][i] *= Float(pan.right)
            }
        }
    }

    private func renderFader(_ stage: AudioLaneProgram.Stage, pan: (left: Float, right: Float)?,
                             channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
                             start: Time, flicksPerSample: Double) {
        if let automation = stage.gainAutomation {
            var curve = MixCursor(automation)
            if let value = curve.constant(from: start, frames: frames, step: flicksPerSample) {
                if value != 1 { for c in 0..<count { VectorOps.scale(channels[c], Float(value), frames) } }
            } else {
                // The tap clock also accounts for playback rate and seeks. Evaluate
                // each sample so a fade never steps at audio buffer boundaries.
                for i in 0..<frames {
                    let flicks = start.flicks + Int64((Double(i) * flicksPerSample).rounded())
                    let gain = Float(curve.value(at: flicks))
                    for c in 0..<count { channels[c][i] *= gain }
                }
            }
        } else if stage.gain != 1 {
            for c in 0..<count { VectorOps.scale(channels[c], stage.gain, frames) }
        }
        if count >= 2 {
            if let automation = stage.panAutomation {
                var curve = MixCursor(automation)
                if let value = curve.constant(from: start, frames: frames, step: flicksPerSample) {
                    let pan = Mixer.panGains(value)
                    if pan.left != 1 { VectorOps.scale(channels[0], Float(pan.left), frames) }
                    if pan.right != 1 { VectorOps.scale(channels[1], Float(pan.right), frames) }
                } else {
                    for i in 0..<frames {
                        let flicks = start.flicks + Int64((Double(i) * flicksPerSample).rounded())
                        let pan = Mixer.panGains(curve.value(at: flicks))
                        channels[0][i] *= Float(pan.left)
                        channels[1][i] *= Float(pan.right)
                    }
                }
            } else if let pan {
                VectorOps.scale(channels[0], pan.left, frames)
                VectorOps.scale(channels[1], pan.right, frames)
            }
        }
    }

    private func renderClips(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
                             start: Time, flicksPerSample: Double) {
        let pieces = program.pieces
        guard !pieces.isEmpty else { return }
        var i = 0
        while i < frames {
            let t = start + Time(flicks: Int64((Double(i) * flicksPerSample).rounded()))
            // The pieces starting at or before t.
            var low = 0, high = pieces.count
            while low < high {
                let mid = (low + high) / 2
                if pieces[mid].range.start <= t { low = mid + 1 } else { high = mid }
            }
            let p = low - 1
            guard p >= 0, pieces[p].range.contains(t) else {
                // Nothing to do until the next piece starts.
                guard low < pieces.count else { return }
                i += max(1, samples(from: t, to: pieces[low].range.start, flicksPerSample))
                continue
            }
            let n = min(frames - i, max(1, samples(from: t, to: pieces[p].range.end, flicksPerSample)))
            for c in 0..<count { stretch[c] = channels[c] + i }
            // Replace samples before delay and reverb can echo the original word.
            let step = flicksPerSample / Double(Time.perSecond)
            let edits = pieces[p].censors
            let first = edits.isEmpty ? 0 : pieces[p].firstCensor(at: t)
            for index in first..<edits.count {
                let (range, word, edit, replacement) = edits[index]
                if range.end <= t { continue }
                if (range.start - t).seconds >= Double(n) * step { break }
                let lo = max(0, samples(from: t, to: range.start, flicksPerSample))
                let hi = min(n, samples(from: t, to: range.end, flicksPerSample))
                guard lo < hi else { continue }
                // Crossfade with the original only where it is allowed to play.
                // Two touching words otherwise restore a full-volume burst
                // between them. A hard cut may put the next word on another tap.
                let protectStart = range.start == pieces[p].range.start
                    || (index > 0 && edits[index - 1].range.end == range.start)
                let protectEnd = range.end == pieces[p].range.end
                    || (index + 1 < edits.count && edits[index + 1].range.start == range.end)
                // A fragment shorter than WordCensor's 3 ms fade can lie
                // entirely in the opposite half of the word. Never feed
                // that fade's original samples into the join or the effects.
                let shortJoin = (protectStart || protectEnd) && range.duration <= Time(seconds: 0.003)
                let duration = word.duration.seconds
                // The tap receives post-fader samples. Give the replacement tone the same envelope.
                let envelope = pieces[p].envelope
                var point = edit.sound == .mute ? 0 : pieces[p].envelopePoint(at: t)
                for j in lo..<hi {
                    let elapsed = (t - word.start).seconds + Double(j) * step
                    let gains = edit.gains(elapsed: elapsed, duration: duration, samples: replacement)
                    let protectedEdge = elapsed <= duration / 2 ? protectStart : protectEnd
                    let original: Float = shortJoin || protectedEdge ? 0 : gains.original
                    var tone = gains.tone
                    if tone != 0, !envelope.isEmpty {
                        let time = Double(j) * step
                        while point + 1 < envelope.count && (envelope[point + 1].time - t).seconds <= time { point += 1 }
                        let a = envelope[point], b = envelope[min(point + 1, envelope.count - 1)]
                        let width = (b.time - a.time).seconds
                        let fraction = width > 0 ? max(0, (time - (a.time - t).seconds) / width) : 0
                        tone *= Float(a.gain + (b.gain - a.gain) * fraction) / max(1, pieces[p].boost)
                    }
                    for c in 0..<count { stretch[c][j] = stretch[c][j] * original + tone }
                }
            }
            let boost = pieces[p].boost
            if boost != 1 { for c in 0..<count { VectorOps.scale(stretch[c], boost, n) } }
            if activePiece != p {
                // After a seek there is no previous piece. Always reset then.
                let kept = activePiece == p - 1 ? continuousPrefixes[p] : 0
                for index in kept..<chains[p].count { chains[p][index].reset() }
                activePiece = p
            }
            if !chains[p].isEmpty {
                let sourceTime = pieces[p].sourceTime(at: t)
                for unit in chains[p] {
                    renderEffect(unit, stretch, count: count, frames: n, first: sourceTime) { sample in
                        let time = start + Time(flicks: Int64((Double(i + sample) * flicksPerSample).rounded()))
                        return pieces[p].sourceTime(at: time)
                    }
                }
            }
            i += n
        }
    }

    /// How many samples from `a` until reaching `b`.
    private func samples(from a: Time, to b: Time, _ flicksPerSample: Double) -> Int {
        Int((Double((b - a).flicks) / flicksPerSample).rounded(.up))
    }
}

/// One forward run through a mixer curve. Audio blocks can start anywhere after a
/// seek. Locate the current span once, then reuse it until its next keyframe.
private struct MixCursor {
    private let curve: Animatable
    private var end = Int64.min
    private var origin: Int64 = 0
    private var width = 0.0
    private var base = 0.0
    private var change = 0.0
    private var custom = false

    init(_ curve: Animatable) { self.curve = curve }

    /// Before or after a recorded move, or on a hold, apply one gain for
    /// the block. The last sample must be strictly before any next key.
    mutating func constant(from start: Time, frames: Int, step: Double) -> Double? {
        locate(start)
        guard !custom, width == 0,
              start.flicks + Int64((Double(frames - 1) * step).rounded()) < end else { return nil }
        return base
    }

    mutating func value(at flicks: Int64) -> Double {
        if flicks >= end { locate(Time(flicks: flicks)) }
        if custom { return curve.value(at: Time(flicks: flicks)) }
        if width == 0 { return base }
        return base + change * (Double(flicks - origin) / width)
    }

    private mutating func locate(_ time: Time) {
        let keys = curve.keyframes
        var low = 0, high = keys.count
        while low < high {
            let mid = (low + high) / 2
            if keys[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        custom = false
        width = 0
        guard low < keys.count else {
            base = keys.last?.value ?? curve.value
            end = .max
            return
        }
        let b = keys[low]
        end = b.time.flicks
        guard low > 0 else {
            base = b.value
            return
        }
        let a = keys[low - 1]
        base = a.value
        // Handles can curve away from equal endpoint values. Keep their
        // interpolation in Core, except for an explicit outgoing hold.
        if let temporal = a.temporal, b.temporal != nil {
            custom = temporal.outgoing != .hold
            return
        }
        if a.easing == .hold || a.value == b.value { return }
        guard a.easing == .linear else { custom = true; return }
        change = b.value - a.value
        origin = a.time.flicks
        width = Double((b.time - a.time).flicks)
    }
}
