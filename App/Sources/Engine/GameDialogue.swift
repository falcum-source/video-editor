import EditorCore
import Foundation

/// A dialogue caption stays an ordinary editable title. The outline, shadow,
/// timed words and position travel with the clip through saves and cuts.
enum GameDialogue {
    static let palette = [
        RGBA(224 / 255, 16 / 255, 30 / 255), RGBA(25 / 255, 200 / 255, 230 / 255),
        RGBA(255 / 255, 211 / 255, 61 / 255), RGBA(72 / 255, 216 / 255, 129 / 255),
        RGBA(181 / 255, 129 / 255, 255 / 255), RGBA(255 / 255, 137 / 255, 46 / 255)
    ]
    static let pop = Time(seconds: 0.04)
    static let hold = Time(seconds: 0.5)
    static let fade = Time(seconds: 0.25)
    static let preset = CaptionPreset(id: "gameDialogue", name: "Game dialogue", style: CaptionStyle(
        maxCharactersPerLine: 22, maxLines: 1, minDuration: .zero, gapToSplit: hold,
        title: title(for: 0), verticalPosition: 0.30, mode: .shortPhrases, maxWordsPerCaption: 3,
        closeGapsUnder: hold, keepNamesAndNumbersTogether: false,
        speakerStyles: palette.indices.map { CaptionSpeakerStyle(speaker: $0, color: palette[$0]) }
    ))

    static func color(for speaker: Int?) -> RGBA {
        palette[max(0, speaker ?? 0) % palette.count]
    }

    static func title(for speaker: Int?) -> TitleContent {
        var title = TitleContent(text: "", fontName: "AvenirNext-Heavy", size: 0.055, outlineWidth: 0.07,
                                 shadowRadius: 0, shadowOffsetX: 0.05, shadowOffsetY: 0.05, uppercase: true,
                                 animation: TitleAnimation(inStyle: .wordPop, outStyle: .fade,
                                                           inDuration: pop, outDuration: fade))
        apply(color(for: speaker), to: &title)
        return title
    }

    static func apply(_ color: RGBA, to title: inout TitleContent) {
        title.color = .white
        title.outline = color
        title.shadow = color.mixed(with: .black, amount: 0.55)
    }

    // Keep a changed speaker colour or exit cut in the same rendering style.
    // Ordinary word-pop titles retain their own fonts and animation curves.
    static func matches(_ title: TitleContent) -> Bool {
        title.fontName == "AvenirNext-Heavy" && title.uppercase &&
        title.animation.inStyle == .wordPop && title.animation.inDuration == pop &&
        title.outline != nil && title.outlineWidth == 0.07 && title.shadow != nil &&
        title.shadowRadius == 0 && title.shadowOffsetX == 0.05 && title.shadowOffsetY == 0.05
    }

    static func glows(_ title: TitleContent) -> Bool {
        matches(title) && title.outline == palette[1]
    }

    /// Like the shared caption rules, prefer the first voice in a tie.
    static func primary(in title: TitleContent) -> Int? {
        var counts: [Int: Int] = [:]
        var order: [Int] = []
        for word in title.words {
            guard let speaker = word.speaker else { continue }
            if counts[speaker] == nil { order.append(speaker) }
            counts[speaker, default: 0] += 1
        }
        return order.max { counts[$0, default: 0] < counts[$1, default: 0] }
    }

    static func ink(_ speaker: Int?, style: CaptionStyle) -> RGBA {
        if let speaker, let chosen = style.speakerStyles.first(where: { $0.speaker == speaker })?.color {
            return chosen
        }
        return color(for: speaker)
    }

    /// Includes the scale on the first frame and the space taken by the outline.
    static func estimatedWidth(of title: TitleContent, in settings: ProjectSettings) -> Double {
        let height = Double(max(1, settings.height)) * title.size
        #if canImport(UIKit)
        let width = Double(TitleLayout.dialogueWidth(title.displayText, letterHeight: height))
        #else
        let width = (Double(title.displayText.count) * 1.15 + 0.24) * height * 1.05
        #endif
        return min(0.88, max(0, width / Double(max(1, settings.width))))
    }

    /// Some recognisers return a whole phrase as one segment. Split only on
    /// whitespace, so accents, contractions and spoken punctuation stay intact.
    private static func tokens(_ word: TranscribedWord) -> [TranscribedWord] {
        let parts = word.text.split(whereSeparator: \.isWhitespace)
        guard parts.count > 1 else { return [word] }
        let duration = max(.zero, word.duration)
        return parts.enumerated().map { index, text in
            let from = duration.scaled(by: Double(index) / Double(parts.count))
            let to = duration.scaled(by: Double(index + 1) / Double(parts.count))
            return TranscribedWord(text: String(text), start: word.start + from, duration: to - from,
                                   confidence: word.confidence, speaker: word.speaker)
        }
    }

    /// Delegate clean-up and speaker/sentence boundaries to Core. For dialogue
    /// the silence budget runs from the last spoken word, even on a short cue.
    static func lines(_ words: [TranscribedWord], style: CaptionStyle, frameRate rate: FrameRate,
                      settings: ProjectSettings? = nil) -> [TimedCaption] {
        guard matches(style.title) else {
            return Project.timedCaptionLines(words, style: style, frameRate: rate)
        }
        var rules = preset.style
        rules.cleanup = style.cleanup
        // Fit roughly one capital per cap height. The renderer measures the
        // exact line and shrinks an unusually long single word to the safe area.
        if let settings, settings.height > 0 {
            let capacity = 0.88 * Double(settings.width) / (Double(settings.height) * 0.055)
            rules.maxCharactersPerLine = Int(min(22, max(1, capacity)))
        }
        let groups = Project.timedCaptionLines(words.flatMap(tokens), style: rules, frameRate: rate)
        var captions: [TimedCaption] = []
        captions.reserveCapacity(groups.count)
        for var group in groups {
            guard let first = group.words.first else { continue }
            // A word can end before the closest frame. Put its title on the
            // frame containing its onset, and retain the precise audio clock
            // for later corrections, exports and Auto censor.
            let start = rate.floor(first.start)
            if captions.last?.range.start == start {
                captions[captions.count - 1].words += group.words
            } else {
                group.range.start = start
                captions.append(group)
            }
        }
        for i in captions.indices {
            guard let last = captions[i].words.last else { continue }
            let start = captions[i].range.start
            let naturalEnd = max(start + rate.frame, rate.floor(last.end + hold))
            let end = i + 1 < captions.count ? min(naturalEnd, captions[i + 1].range.start) : naturalEnd
            captions[i].range = TimeRange(start: start, end: end)
            captions[i].text = captions[i].words.map(\.text).joined(separator: " ")
        }
        return captions
    }

    /// Core uses speaker colours for the face. Here they colour the stroke
    /// and extrusion. Keep the existing words, keyframes and clip identity.
    static func finish(in project: inout Project, trackID: UUID, style: CaptionStyle) {
        guard matches(style.title),
              let t = project.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        for i in project.tracks[t].clips.indices {
            let clip = project.tracks[t].clips[i]
            guard var title = clip.title, matches(title) else { continue }
            apply(ink(primary(in: title), style: style), to: &title)
            let cut = i + 1 < project.tracks[t].clips.count &&
                      project.tracks[t].clips[i + 1].start == clip.end &&
                      project.tracks[t].clips[i + 1].title != nil
            title.animation.outStyle = cut ? .none : .fade
            project.tracks[t].clips[i].title = title
        }
    }

    /// A word is fully legible on its first frame. Its scale drives the
    /// renderer's short exposure blur. Earlier words stay put during the pop.
    static func frame(_ title: TitleContent, at time: Time, clipDuration: Time,
                      wordClockOffset: Time = .zero, frameDuration: Time = .zero) -> TitleFrameState {
        guard matches(title) else {
            return title.layout(at: time, clipDuration: clipDuration, wordClockOffset: wordClockOffset)
        }
        let count = TitleContent.wordRanges(in: title.displayText).count
        guard count > 0, clipDuration > .zero else { return TitleFrameState(opacity: 0) }
        var words = [TitleWordState]()
        words.reserveCapacity(count)
        var last = Time.zero
        for index in 0..<count {
            var start = title.words.count == count ? title.words[index].start - wordClockOffset :
                clipDuration.scaled(by: Double(index) / Double(count))
            // Only the drawing clock snaps. A first word just inside the
            // opening frame and words on the final frame stay fully legible.
            if start >= .zero && start < clipDuration {
                if index == 0 && start < frameDuration { start = .zero }
                start = min(start, max(.zero, clipDuration - frameDuration))
            }
            if start < clipDuration { last = max(last, start) }
            let elapsed = time - start
            let remaining = 1 - min(1, max(0, elapsed.seconds / pop.seconds))
            words.append(elapsed < .zero ? TitleWordState(opacity: 0) :
                TitleWordState(scale: 1 + 0.05 * remaining * remaining))
        }
        var opacity = 1.0
        if title.animation.outStyle == .fade {
            // Never make the last word start halfway through a fade.
            let duration = min(title.animation.outDuration, clipDuration - last)
            if duration > .zero {
                opacity = min(1, max(0, (clipDuration - time).seconds / duration.seconds))
            }
        }
        return TitleFrameState(opacity: opacity, words: words)
    }
}
