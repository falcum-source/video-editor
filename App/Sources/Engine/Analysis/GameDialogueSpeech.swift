import EditorCore
import Foundation

/// New recognition only. Never reinterpret a saved transcript, manual speaker
/// decision or an explicit track selection as an automatic choice.
enum GameDialogueSpeech {
    private enum Feed { case game, mic, chat }

    /// Only unambiguous routing labels. "Game chat" names a chat feed, and
    /// "Mix 1" says nothing about what is in it. Keep unknowns unchanged.
    private struct Route {
        var feeds: Set<Feed> = []
        var mix = false

        init(_ name: String?) {
            let label = (name ?? "").lowercased()
            let words = Set(label.split { !$0.isLetter && !$0.isNumber }.map(String.init))
            let joined = label.contains("+") || label.contains("&") || label.contains(",")
            mix = words.contains("mix") && !words.isDisjoint(with: ["full", "master"])
            if !words.isDisjoint(with: ["mic", "microphone", "headset"]) { feeds.insert(.mic) }
            if !words.isDisjoint(with: ["chat", "discord", "teamspeak"]) { feeds.insert(.chat) }
            if !words.isDisjoint(with: ["game", "gameplay"]), joined || mix || feeds.isEmpty { feeds.insert(.game) }
            if feeds.count > 1 && joined { mix = true }
            if mix || joined {
                let known: Set<String> = ["full", "master", "mix", "game", "gameplay", "mic", "microphone",
                                          "headset", "chat", "discord", "teamspeak", "voice", "audio"]
                // An extra component such as "Guest" could be unique to this mix.
                if !words.isSubset(of: known) { mix = false; feeds.removeAll() }
            }
        }
    }

    /// Only new Automatic recordings reach this path. If a named master
    /// duplicates known stems, require audible replacements for every feed.
    /// An empty result means the recording is silent, never "all tracks".
    static func selection(count: Int, preferred: [Int], names: [String?] = [],
                          active: (Int) throws -> Bool) throws -> [Int] {
        var checked: [Int: Bool] = [:]
        func audible(_ index: Int) throws -> Bool {
            if let known = checked[index] { return known }
            let value = try active(index)
            checked[index] = value
            return value
        }
        var selected = try preferred.filter(audible)
        if selected.isEmpty { selected = try (0..<count).filter(audible) }
        guard names.count == count, !selected.isEmpty else { return selected }
        let routes = names.map(Route.init)
        let stems = routes.indices.filter { !routes[$0].mix && routes[$0].feeds.count == 1 }
        let available = Set(stems.flatMap { routes[$0].feeds })
        var result = Set(selected)
        for index in selected where routes[index].mix {
            let needed = routes[index].feeds.isEmpty ? available : routes[index].feeds
            guard needed.count >= 2, needed.isSubset(of: available) else { continue }
            let candidates = stems.filter { routes[$0].feeds.isSubset(of: needed) }
            let alternatives = try candidates.filter(audible)
            guard alternatives.count == candidates.count else { continue }
            result.remove(index)
            result.formUnion(alternatives)
        }
        return result.sorted()
    }

    /// Preserve frame boundaries across decoder packets. Early exit at the
    /// recognizer's 20 ms / -60 dBFS silence floor, even for a short shout.
    struct Activity {
        private let frame: Int
        private var count = 0
        private var energy = 0.0

        init(sampleRate: Double) {
            frame = max(1, Int((sampleRate * 0.02).rounded()))
        }

        mutating func add(_ samples: [Float]) -> Bool {
            for x in samples {
                if x.isFinite { energy += Double(x) * Double(x) }
                count += 1
                if count == frame {
                    if audibleTail { return true }
                    count = 0
                    energy = 0
                }
            }
            return false
        }

        var audibleTail: Bool { count > 0 && energy >= Double(count) * 1e-6 }
    }

    /// Recognition and recovery both use chunk-local times. Check these before
    /// stitching chunks, while the original PCM is already in memory. Confidence
    /// zero is Apple's "unknown". Never reject a word solely for missing a score.
    static func filter(_ words: [TranscribedWord], samples: [Float], sampleRate: Double) -> [TranscribedWord] {
        guard !words.isEmpty, !samples.isEmpty, sampleRate.isFinite,
              (8_000...192_000).contains(sampleRate) else { return [] }
        let frame = Int((0.01 * sampleRate).rounded())
        var sound = IndexSet()
        for start in stride(from: 0, to: samples.count, by: frame) {
            let end = min(start + frame, samples.count)
            var energy = 0.0
            for i in start..<end where samples[i].isFinite {
                let x = Double(samples[i])
                energy += x * x
            }
            // Below the mixdown floor to retain quiet words recovered with gain.
            if energy > Double(end - start) * 1e-8 { sound.insert(start / frame) }
        }
        guard !sound.isEmpty else { return [] }
        return words.enumerated().compactMap { index, word in
            var result = word
            let start = max(0, Int((word.start.seconds * sampleRate).rounded(.down)))
            let end = min(samples.count, start + max(frame, Int((word.duration.seconds * sampleRate).rounded(.up))))
            guard start < end else { return nil }
            let firstFrame = start / frame, lastFrame = (end - 1) / frame
            // A short tolerance covers timestamp quantization and words reported
            // without duration. Never borrow a distant line across a silent gap.
            let margin = lastFrame - firstFrame <= 3 ? 3 : 0
            guard let first = sound.integerGreaterThanOrEqualTo(max(0, firstFrame - margin)),
                  first <= lastFrame + margin else { return nil }
            if word.confidence > 0 && word.confidence < 0.05 {
                let lo = max(0, start - 3 * frame), hi = min(samples.count, end + 3 * frame)
                let audio = samples[lo..<hi]
                let peak = audio.reduce(Float.zero) { max($0, abs($1)) }
                guard peak.isFinite, peak > 0 else { return nil }
                let normalized = audio.map { $0 / peak }
                guard SpeechPresence.analyze(normalized, sampleRate: sampleRate).activeSeconds > 0 else { return nil }
            }
            if first > firstFrame + 3, first <= lastFrame {
                let onset = Time(seconds: Double(first * frame) / sampleRate)
                let duration = word.duration - (onset - word.start)
                if duration > .zero, index + 1 == words.count || onset < words[index + 1].start {
                    result.start = onset
                    result.duration = duration
                }
            }
            return result
        }
    }
}
