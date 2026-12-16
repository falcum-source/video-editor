import EditorCore
import Foundation

/// What "Find highlights" looks at and how it picks.
struct HighlightOptions: Equatable, Sendable {
    var settings = HighlightSettings.standard
    var weights = HighlightWeights.standard
    var keywords = HighlightKeywords.standard
    /// A part of the picture to watch (the kill feed): reads the frames. nil: none.
    var region: HighlightRegion? = nil
    /// The sound stream with the player's voice (0 = the first). Automatic
    /// prefers a known mic, falling back to the last track of unlabelled files.
    var voiceStream: Int? = nil
    /// Reads the frames for motion even without a region (every frame is decoded: slow on hours of video). A file
    /// read for scene detection has its motion already.
    var readPicture = false

    init(settings: HighlightSettings = .standard, weights: HighlightWeights = .standard,
         keywords: HighlightKeywords = .standard, region: HighlightRegion? = nil, voiceStream: Int? = nil,
         readPicture: Bool = false) {
        self.settings = settings; self.weights = weights; self.keywords = keywords; self.region = region
        self.voiceStream = voiceStream; self.readPicture = readPicture
    }
}

extension HighlightOptions {
    /// A previous scan may have looked at a different area. Never use a disabled cue.
    func score(_ signals: HighlightSignals, words: [TranscriptWord]) -> HighlightScores {
        var input = signals
        if region == nil || region?.clamped != signals.region {
            input.video?.region = []
        }
        return HighlightScorer.score(input, keywordHits: keywords.hits(in: words), weights: weights)
    }

    mutating func setPhrases(_ text: String) {
        keywords = .standard
        for part in text.prefix(512).split(separator: ",").prefix(24) {
            let phrase = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !phrase.isEmpty { keywords.phrases[phrase] = 1 }
        }
    }
}

/// Trimming the pads, changing Count or moving Threshold does not change any
/// cue. Keep one score per scan so long transcripts need no re-tokenisation.
struct HighlightRanking: Sendable {
    private let weights: HighlightWeights
    private let keywords: HighlightKeywords
    private let region: HighlightRegion?
    let scores: HighlightScores
    let duration: Time

    init(_ signals: HighlightSignals, words: [TranscriptWord], options: HighlightOptions) {
        weights = options.weights
        keywords = options.keywords
        region = options.region
        duration = signals.duration
        scores = options.score(signals, words: words)
    }

    func matches(_ options: HighlightOptions) -> Bool {
        weights == options.weights && keywords == options.keywords && region == options.region
    }
}

struct HighlightReview: Sendable {
    let id = UUID()
    let items: [Highlight]
    let bars: [Double]

    init(signals: HighlightSignals, words: [TranscriptWord], options: HighlightOptions,
         range: TimeRange, rate: FrameRate) {
        self.init(ranking: HighlightRanking(signals, words: words, options: options),
                  settings: options.settings, range: range, rate: rate)
    }

    init(ranking: HighlightRanking, settings: HighlightSettings, range: TimeRange, rate: FrameRate) {
        let scores = ranking.scores
        items = HighlightFinder.find(scores, duration: ranking.duration, settings: settings,
                                     within: range, frameRate: rate)
        let first = max(0, Int(range.start.seconds.rounded(.down)))
        let end = min(scores.seconds.count, Int(range.end.seconds.rounded(.up)))
        guard first < end else { bars = []; return }
        let count = min(128, end - first)
        bars = (0..<count).map { index in
            let a = first + index * (end - first) / count
            let b = first + (index + 1) * (end - first) / count
            return scores.seconds[a..<b].max() ?? 0
        }
    }

    static func jump(_ item: Highlight, clip: Clip, rate: FrameRate) -> Time {
        rate.snap(clip.timelineTime(atSource: item.peak)).clamped(clip.start, max(clip.start, clip.end - rate.frame))
    }
}
