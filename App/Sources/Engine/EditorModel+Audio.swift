import AVFoundation
import Combine
import EditorCore
import Foundation

// Finishing the sound: loudness measurement and normalisation (EBU R128), noise profiles for noise reduction, the
// track mixer and the meters. Core: LoudnessMeter.swift, TruePeakLimiter.swift, SpectralDenoise.swift,
// DeEssHum.swift, Mixer.swift. Docs: docs/effects-and-keyframes.md, "Loudness, noise reduction and mixer".

/// What a loudness measurement or normalisation covers.
enum LoudnessScope: Hashable {
    /// One clip's own sound (a picture with linked sound: that sound clip), before its track's fader and pan.
    case clip(UUID)
    /// Every clip of a track together, after the track's effects, fader and pan, before submixes, sends and the
    /// master.
    case track(UUID)
    /// The whole mix, as it is exported.
    case mix
}

/// How far a loudness measurement has got, for a progress bar. `model.loudnessProgress`.
final class LoudnessProgress: ObservableObject {
    /// 0…1 while measuring.
    @Published private(set) var fraction: Double = 0
    @Published private(set) var isMeasuring = false
    /// The last finished measurement.
    @Published private(set) var lastReport: LoudnessReport?

    private let lock = NSLock()
    private var cancelled = false

    /// Stops the measurement going on (it then ends without a result and changes nothing).
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func begin() -> Bool {
        guard !isMeasuring else { return false }
        lock.lock(); cancelled = false; lock.unlock()
        fraction = 0
        isMeasuring = true
        return true
    }

    func report(_ value: Double) { if isMeasuring { fraction = min(max(value, 0), 1) } }

    func end(_ report: LoudnessReport?) {
        if let report { lastReport = report }
        isMeasuring = false
        fraction = 0
    }
}

/// A built timeline handed to the measuring thread (only that thread uses it from then on).
private struct MeasuredTimeline: @unchecked Sendable {
    let built: BuiltTimeline
}

extension EditorModel {
    @discardableResult
    func enhanceVoice(clipID: UUID, strength: Double = VoiceEnhancer.defaultStrength) -> Bool {
        guard let sound = soundClip(of: clipID) else {
            message = "Select a clip with sound."
            return false
        }
        return proEdit("Enhance voice") { _ = try $0.enhanceVoice(sound.id, strength: strength) }
    }

    func setVoiceMic(_ mic: VoiceMic, of effectID: UUID, in clipID: UUID) {
        guard let sound = soundClip(of: clipID) else { return }
        _ = proEdit("Microphone") { try $0.setVoiceMic(mic, of: effectID, in: sound.id) }
    }

    /// Measure privately, including the clip's compressor, so every pass can be undone together.
    @MainActor
    func makeVoiceLevel(target: Double = VoiceLevel.defaultTarget) async -> Bool {
        guard !isGone, !Task.isCancelled else { return false }
        let progress = loudnessProgress
        let original = project
        let ids = original.voiceClips(for: selectedIDs)
        guard !ids.isEmpty, target.isFinite, progress.begin() else { return false }
        defer { progress.end(nil) }
        await open()
        guard !isGone, !Task.isCancelled, project.matchesLoudnessScan(original) else { return false }
        let sources = AudioScanSources(library)
        var trial = original
        var gains = [UUID: Double]()
        for (index, id) in ids.enumerated() {
            for pass in 0..<VoiceLevel.passes {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                let base = Double(index * VoiceLevel.passes + pass)
                let total = Double(ids.count * VoiceLevel.passes)
                guard let report = await measureIsolated(.clip(id), from: trial, sources: sources, progress: {
                    progress.report((base + $0) / total)
                }) else { return false }
                guard let correction = VoiceLevel.correction(report, target: target) else { break }
                guard let applied = try? trial.changeClipGain(id, by: correction) else {
                    message = "Unlock the voice track before setting its level."
                    return false
                }
                guard abs(applied) > 0.001 else { break }
                gains[id, default: 0] += applied
            }
        }
        guard !gains.isEmpty, !progress.isCancelled, !Task.isCancelled else { return false }
        guard await readyForAudioEdit(sources, measuring: original) else { return false }
        return proEdit("Make voice level") { p in
            for (id, gain) in gains { _ = try p.changeClipGain(id, by: gain) }
        }
    }

    // MARK: Loudness

    /// Measures integrated loudness, loudness range, true peak and the loudest momentary and short-term loudness
    /// of a clip, a track or the whole mix, reading the mixed sound in the background (`loudnessProgress` shows
    /// how far). `LoudnessReport.silent` when there is no sound, it was cancelled, or another measurement is
    /// going on (then `message` says so).
    @MainActor
    func measureLoudness(scope: LoudnessScope) async -> LoudnessReport {
        guard loudnessProgress.begin() else {
            message = "A loudness measurement is already going on."
            return .silent
        }
        let sources = AudioScanSources(library)
        let original = project
        let report = await measureIsolated(scope, from: original, sources: sources) { [loudnessProgress] in
            loudnessProgress.report($0)
        }
        guard report != nil, await readyForAudioEdit(sources, measuring: original) else {
            loudnessProgress.end(nil)
            return .silent
        }
        loudnessProgress.end(report)
        return report ?? .silent
    }

    /// Brings a clip, every clip of a track (each on its own), or the whole mix (with the master fader) to a
    /// loudness, as one undo step ("Normalise loudness"). Clip gains go up to +12 dB at their loudest point;
    /// peaks aren't limited here (an export with a `loudnessTarget` has a limiter). False, with `message`, when
    /// nothing changed.
    @MainActor
    @discardableResult
    func normalizeLoudness(target: LoudnessTarget, scope: LoudnessScope) async -> Bool {
        guard !isGone, !Task.isCancelled else { return false }
        guard loudnessProgress.begin() else {
            message = "A loudness measurement is already going on."
            return false
        }
        defer { loudnessProgress.end(nil) }
        let original = project
        let sources = AudioScanSources(library)
        snapshotBefore("Normalise loudness")
        let progress = loudnessProgress

        switch scope {
        case .mix:
            guard let report = await measureIsolated(.mix, from: original, sources: sources, progress: {
                progress.report($0)
            }) else { return false }
            guard let gain = report.gain(to: target) else { return nothingToNormalise() }
            let wanted = original.masterVolume * Mixer.gain(decibels: gain)
            guard await readyForAudioEdit(sources, measuring: original) else { return false }
            let done = proEdit("Normalise loudness") { try $0.setMasterVolume(wanted) }
            if done, wanted > Mixer.volumeRange.upperBound {
                message = "The mix is too quiet to reach \(Int(target.lufs.rounded())) LUFS with the master alone."
            }
            return done

        case .clip, .track:
            // The clips that play sound, each once.
            var ids: [UUID] = []
            switch scope {
            case .clip(let id): ids = project.soundClip(for: id).map { [$0.id] } ?? []
            case .track(let id):
                for clip in project.track(id)?.clips ?? [] {
                    if let sound = project.soundClip(for: clip.id), !ids.contains(sound.id) { ids.append(sound.id) }
                }
            case .mix: break
            }
            var gains: [UUID: Double] = [:]
            for (n, id) in ids.enumerated() {
                let count = Double(ids.count)
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard let report = await measureIsolated(.clip(id), from: original, sources: sources, progress: {
                    progress.report((Double(n) + $0) / count)
                }) else { return false }
                if let gain = report.gain(to: target) { gains[id] = gain }
            }
            guard !gains.isEmpty else { return nothingToNormalise() }
            var short = false
            guard await readyForAudioEdit(sources, measuring: original) else { return false }
            let done = proEdit("Normalise loudness") { p in
                for (id, gain) in gains {
                    let got = try p.changeClipGain(id, by: gain)
                    if got < gain - 0.05 { short = true }
                }
            }
            if done, short { message = "Some clips are too quiet to reach \(Int(target.lufs.rounded())) LUFS: they were raised by 12 dB at most." }
            return done
        }
    }

    private func nothingToNormalise() -> Bool {
        if !loudnessProgress.isCancelled, !Task.isCancelled, !isGone { message = "There's no sound there to normalise." }
        return false
    }

    /// The gain and limiter an export needs to reach `target` over its range (nil: no target). Throws
    /// `CancellationError` when the export's own task was cancelled.
    @MainActor
    func exportFinish(_ target: LoudnessTarget?, project: Project, sources: ExportAudioSources) async throws -> AudioFinish? {
        guard let target else { return nil }
        // The meter needs its own effects taps but exactly the same microphones.
        guard let made = CompositionBuilder.build(project, library: library, filler: nil, exportAudio: sources) else {
            throw ExportError.failed("Couldn’t prepare all the audio for loudness measurement. Check the recording and export again.")
        }
        try await sources.verify()
        let timeline = MeasuredTimeline(built: made)
        let job = Task.detached(priority: .userInitiated) {
            do {
                return try LoudnessAnalyzer.measure(timeline.built, range: sources.range, progress: { _ in },
                                                    isCancelled: { Task.isCancelled })
            } catch LoudnessAnalyzer.Failure.reading(let reason) {
                // Preserve the queue's recovery path for an interrupted reader.
                throw ExportRenderer.Failure.reading(reason)
            }
        }
        // The export being cancelled stops the measuring too.
        let report = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        // Silence: nothing to bring up, but the limiter still guards the peaks.
        return AudioFinish(gain: report.gain(to: target) ?? 0)
    }

    /// Measures a scope on a project of its own (the other clips or tracks left out); nil when cancelled or it
    /// couldn't be read (with `message`).
    @MainActor
    private func measureIsolated(_ scope: LoudnessScope, from source: Project, sources: AudioScanSources,
                                 progress: @escaping (Double) -> Void) async -> LoudnessReport? {
        await open()
        guard !isGone, !Task.isCancelled, !loudnessProgress.isCancelled else { return nil }
        guard let found = loudnessProject(scope, from: source) else { return .silent }
        let (isolated, range) = found
        guard let made = CompositionBuilder.build(isolated, library: library, filler: nil,
                                                 measuredSources: sources) else { return .silent }
        guard await sources.isCurrent(all: false) else {
            if !Task.isCancelled, !isGone { message = "The recording changed. Reopen it before measuring again." }
            return nil
        }
        guard !isGone, !Task.isCancelled, !loudnessProgress.isCancelled else { return nil }
        let timeline = MeasuredTimeline(built: made)
        let state = loudnessProgress
        let job = Task.detached(priority: .userInitiated) { () -> Result<LoudnessReport, Error> in
            Result {
                try LoudnessAnalyzer.measure(timeline.built, range: range, progress: { value in
                    DispatchQueue.main.async { progress(value) }
                }, isCancelled: { state.isCancelled || Task.isCancelled })
            }
        }
        let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, !state.isCancelled, !isGone else { return nil }
        switch result {
        case .success(let report): return report
        case .failure(let error):
            if !(error is CancellationError) { message = "The sound couldn't be measured. \(error.localizedDescription)" }
            return nil
        }
    }

    /// The project as the scope sounds alone, and the stretch to measure.
    private func loudnessProject(_ scope: LoudnessScope, from source: Project? = nil) -> (Project, TimeRange)? {
        var p = source ?? project
        switch scope {
        case .mix:
            guard p.duration > .zero else { return nil }
            return (p, TimeRange(start: .zero, end: p.duration))
        case .track(let id):
            guard let track = p.track(id), let first = track.clips.first, let last = track.clips.last else { return nil }
            for i in p.tracks.indices {
                p.tracks[i].solo = false
                if p.tracks[i].id != id { p.tracks[i].muted = true }
            }
            // With its own effects, straight to the master: no submixes, sends or master effects.
            var routing = MixRouting(tracks: p.mix.track(id).map { [$0] } ?? [])
            for i in routing.tracks.indices {
                routing.tracks[i].output = nil
                routing.tracks[i].sends = []
            }
            p.mix = routing
            p.masterVolume = 1
            return (p, TimeRange(start: first.start, end: last.end))
        case .clip(let id):
            guard let sound = p.soundClip(for: id) else { return nil }
            for i in p.tracks.indices {
                p.tracks[i].clips = p.tracks[i].clips.filter { $0.id == sound.id }
                p.tracks[i].solo = false
                if !p.tracks[i].clips.isEmpty {
                    // The clip's own sound: the track's fader and pan left out.
                    p.tracks[i].muted = false
                    p.tracks[i].volume = 1
                    p.tracks[i].pan = 0
                }
            }
            // No track, submix or master effects either.
            p.mix = MixRouting()
            p.masterVolume = 1
            return (p, sound.range)
        }
    }

    /// An edit made once no drag is going on (a drag takes every change into its own undo step).
    @MainActor
    private func readyForAudioEdit(_ sources: AudioScanSources, measuring original: Project? = nil) async -> Bool {
        while isDragging, !isGone {
            if original != nil, loudnessProgress.isCancelled { return false }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return false }
        }
        guard !isGone, !Task.isCancelled else { return false }
        let current = await sources.isCurrent(all: true)
        guard !isGone, !Task.isCancelled else { return false }
        guard current, !isDragging else {
            message = "The recording or timeline changed during the scan. Try again."
            return false
        }
        if let original {
            guard !loudnessProgress.isCancelled else { return false }
            guard project.matchesLoudnessScan(original) else {
                message = "The timeline changed during measurement. Try again."
                return false
            }
        }
        return true
    }

    // MARK: Noise reduction

    /// Learns what a clip's background noise sounds like and gives it to the clip's noise reduction (adding one
    /// if it has none), as one undo step ("Learn noise"). `range`: a stretch of the timeline inside the clip
    /// that holds only noise; nil: the quietest tenth of the clip (its first two minutes) is taken as the noise.
    /// False, with `message`, when there was no sound to learn from.
    @MainActor
    @discardableResult
    func learnNoiseProfile(clipID: UUID, range: TimeRange?) async -> Bool {
        guard !isGone, !Task.isCancelled else { return false }
        guard let target = NoiseLearningTarget(project, clipID: clipID) else {
            message = "Choose one audio stream to learn its background noise."
            return false
        }
        await open()
        let sound = target.sound
        guard !isGone, !Task.isCancelled, target.matches(project) else { return false }
        guard let media = library.entry(target.item.id), let track = media.audio(stream: sound.audioStreamIndex) else {
            message = "That clip has no sound to learn the noise from."
            return false
        }
        // The stretch of the file to read.
        var source = sound.sourceRange
        if let range {
            let inside = TimeRange(start: max(range.start, sound.start), end: min(range.end, sound.end))
            guard inside.duration > .zero else {
                message = "Mark a stretch inside the clip."
                return false
            }
            let a = sound.sourceTime(at: inside.start), b = sound.sourceTime(at: inside.end)
            source = TimeRange(start: min(a, b), end: max(a, b))
        }
        source = TimeRange(start: source.start, duration: min(source.duration, EditorModel.noiseReadLimit))
        let marked = range != nil
        let sources = AudioScanSources(library)
        sources.include(target.item, source: media)
        guard await sources.isCurrent(all: false), target.matches(project) else {
            if !Task.isCancelled, !isGone { message = "The recording changed. Reopen it before learning noise." }
            return false
        }
        guard !isGone, !Task.isCancelled else { return false }
        let asset = media.asset
        let job = Task.detached(priority: .userInitiated) { () -> NoiseProfile? in
            guard let samples = try? EditorModel.readMono(asset: asset, track: track, range: source),
                  !Task.isCancelled else { return nil }
            let rate = LoudnessAnalyzer.sampleRate
            return NoiseProfile.learn(from: samples, sampleRate: rate, range: marked ? 0..<samples.count : nil,
                                      transform: AccelerateFFT(size: SpectralFrames.size(sampleRate: rate)))
        }
        let learned = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard await readyForAudioEdit(sources) else { return false }
        guard target.matches(project) else {
            message = "The audio changed during the scan. Learn the noise again."
            return false
        }
        guard let learned else {
            message = marked ? "That stretch is too short or silent: mark at least a tenth of a second of noise."
                : "No noise could be found in that clip."
            return false
        }
        return proEdit("Learn noise") { try target.apply(learned, to: &$0) }
    }

    /// The most of a file read to learn noise from.
    static let noiseReadLimit = Time(seconds: 120)

    /// A stretch of a file's sound as 48 kHz mono floats.
    static func readMono(asset: AVAsset, track: AVAssetTrack, range: TimeRange,
                         alignToSource: Bool = false) throws -> [Float] {
        var decoded = IndexSet()
        return try readMono(asset: asset, track: track, range: range, alignToSource: alignToSource, decoded: &decoded)
    }

    /// A zero-filled gap keeps the clock aligned, but cannot demonstrate silence.
    static func readMono(asset: AVAsset, track: AVAssetTrack, range: TimeRange,
                         alignToSource: Bool, decoded: inout IndexSet) throws -> [Float] {
        decoded.removeAll()
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range.cm
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: LoudnessAnalyzer.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw LoudnessAnalyzer.Failure.reading(nil) }
        reader.add(output)
        guard reader.startReading() else { throw LoudnessAnalyzer.Failure.reading(reader.error) }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let frames = Int((range.duration.seconds * LoudnessAnalyzer.sampleRate).rounded(.up))
        var all = [Float](repeating: 0, count: alignToSource ? frames : 0)
        if !alignToSource { all.reserveCapacity(frames) }
        var block: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            if alignToSource { BackgroundWork.shared.waitWhilePaused() }
            try Task.checkCancellation()
            guard SampleBufferPCM.floats(buffer, into: &block) else { continue }
            if alignToSource {
                let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
                guard stamp.isNumeric, block.count == CMSampleBufferGetNumSamples(buffer),
                      let format = CMSampleBufferGetFormatDescription(buffer),
                      let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      pcm.mChannelsPerFrame == 1, pcm.mBytesPerFrame == 4, pcm.mSampleRate == LoudnessAnalyzer.sampleRate,
                      let offset = Int(exactly: ((Time(stamp) - range.start).seconds * LoudnessAnalyzer.sampleRate).rounded())
                else { continue }
                decoded.insert(integersIn: SpeakerReadWindow.place(block, at: offset, into: &all))
            } else {
                all += block
            }
        }
        if reader.status == .failed || (alignToSource && reader.status != .completed) {
            throw LoudnessAnalyzer.Failure.reading(reader.error)
        }
        return all
    }

    // MARK: Track mixer (one undo step each; wrap a slider in beginDrag/endDrag)

    @discardableResult
    func setTrackVolume(_ trackID: UUID, _ volume: Double) -> Bool {
        edit("Track volume") { try $0.setTrackVolume(trackID, to: volume) }
    }

    @discardableResult
    func setTrackPan(_ trackID: UUID, _ pan: Double) -> Bool {
        edit("Pan") { try $0.setTrackPan(trackID, to: pan) }
    }

    @discardableResult
    func setTrackMuted(_ trackID: UUID, _ muted: Bool) -> Bool {
        edit(muted ? "Mute track" : "Unmute track") { try $0.setTrackMuted(trackID, muted) }
    }

    @discardableResult
    func setTrackSolo(_ trackID: UUID, _ solo: Bool, exclusive: Bool = false) -> Bool {
        edit(solo ? "Solo track" : "Unsolo track") { try $0.setTrackSolo(trackID, solo, exclusive: exclusive) }
    }

    @discardableResult
    func setMasterVolume(_ volume: Double) -> Bool {
        edit("Master volume") { try $0.setMasterVolume(volume) }
    }
}
