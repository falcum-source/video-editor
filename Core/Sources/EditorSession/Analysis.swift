import EditorCore
import Foundation

// The sound and picture analysis for the comparison with the Windows core (Windows/core/tests/analysis_agrees.rs):
// the request `{"op": "analyze", "analysis": {…}}` runs one of the Swift analyses on numbers sent with it, and the
// answer's `analysis` holds what it found. Nothing in the project changes.

extension EditorSession {
    struct AnalysisRequest: Decodable {
        /// "beats", "onsets", "sync", "scenes" or "silences".
        var kind: String
        var sampleRate: Double?
        var samples: [Float]?
        /// The other recording, for "sync".
        var other: [Float]?
        var maxLag: Time?
        var beatSettings: BeatSettings?
        /// For "scenes": each frame's time and histogram, in order.
        var times: [Time]?
        var histograms: [[Float]]?
        var range: TimeRange?
        var flashWindow: Time?
        var sceneSettings: SceneDetectionSettings?
        /// For "silences": the level curve in dB (null for −∞) every `step` from `start`.
        var levels: [Double?]?
        var start: Time?
        var step: Time?
        var silenceSettings: SilenceSettings?
        var frameRate: FrameRate?
        /// For "musicRemix": the length wanted, the grid to use (found when none) and the settings.
        var target: Time?
        var grid: BeatGrid?
        var remixSettings: MusicRemixSettings?
    }

    struct AnalysisAnswer: Encodable {
        var grid: BeatGrid?
        var strength: [Float]?
        var low: [Float]?
        var rate: Double?
        var offset: Time?
        var confidence: Double?
        var correlation: Double?
        var difference: [Float]?
        var flash: [Float]?
        var cuts: [SceneCut]?
        var ranges: [TimeRange]?
        var plan: MusicRemixPlan?
        var remixError: String?
    }

    func analysis(_ r: AnalysisRequest) throws -> AnalysisAnswer {
        var out = AnalysisAnswer()
        let signal = AnalysisSignal(sampleRate: r.sampleRate ?? 0, samples: r.samples ?? [])
        switch r.kind {
        case "beats":
            out.grid = BeatDetector.analyze(signal, settings: r.beatSettings ?? BeatSettings())
        case "onsets":
            let env = BeatDetector.onsetEnvelope(signal)
            out.strength = env.strength; out.low = env.low; out.rate = env.rate
        case "sync":
            let other = AnalysisSignal(sampleRate: r.sampleRate ?? 0, samples: r.other ?? [])
            if let found = AudioSync.offset(of: other, against: signal, maxLag: r.maxLag) {
                out.offset = found.offset; out.confidence = found.confidence; out.correlation = found.correlation
            }
        case "scenes":
            var builder = SceneSignalBuilder(mediaID: UUID(), range: r.range ?? TimeRange(start: .zero, duration: .zero),
                                             flashWindow: r.flashWindow ?? Time(seconds: 0.3))
            for (t, h) in zip(r.times ?? [], r.histograms ?? []) { builder.add(time: t, histogram: h) }
            let found = builder.finish()
            out.difference = found.difference; out.flash = found.flash
            out.cuts = found.cuts(r.sceneSettings ?? .standard)
        case "silences":
            out.ranges = SilenceDetector.silences(levels: (r.levels ?? []).map { $0 ?? -.infinity }, start: r.start ?? .zero,
                                                  step: r.step ?? Time(seconds: 0.01),
                                                  settings: r.silenceSettings ?? SilenceSettings(),
                                                  frameRate: r.frameRate ?? .fps30)
        case "musicRemix":
            do {
                out.plan = try MusicRemixer.plan(signal, grid: r.grid, target: r.target ?? .zero,
                                                 settings: r.remixSettings ?? MusicRemixSettings())
            } catch {
                out.remixError = "\(error)"
            }
        default:
            throw Unknown.op("analyze \(r.kind)")
        }
        return out
    }
}
