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
        speakerStyles: palette.indices.map { speakerStyle($0, ink: palette[$0]) },
        followSpeaker: true
    ))

    static func color(for speaker: Int?) -> RGBA {
        palette[max(0, speaker ?? 0) % palette.count]
    }

    static func title(for speaker: Int?) -> TitleContent {
        var title = TitleContent(text: "", fontName: "AvenirNext-Heavy", size: 0.055, outlineWidth: 0.07,
                                 shadow: RGBA(0, 0, 0, 0.5), shadowRadius: 0.10,
                                 shadowOffsetX: 0, shadowOffsetY: 0.09, uppercase: true,
                                 animation: TitleAnimation(inStyle: .wordSnap, outStyle: .fade,
                                                           inDuration: pop, outDuration: fade),
                                 extrudeOffsetX: 0.05, extrudeOffsetY: 0.05, glowRadius: 0.18)
        apply(color(for: speaker), to: &title)
        return title
    }

    static func speakerStyle(_ id: Int, ink: RGBA) -> CaptionSpeakerStyle {
        CaptionSpeakerStyle(speaker: id, color: .white, outline: ink, glow: glow(ink))
    }

    private static func glow(_ ink: RGBA) -> RGBA? {
        ink == palette[1] ? RGBA(ink.red, ink.green, ink.blue, 0.75) : nil
    }

    static func apply(_ color: RGBA, to title: inout TitleContent) {
        title.color = .white
        title.outline = color
        if title.animation.inStyle == .wordPop {
            // Early projects used the shadow as their only depth layer.
            title.shadow = color.mixed(with: .black, amount: 0.55)
        } else {
            title.extrude = CaptionSpeakerStyle.extrusion(of: color)
            title.glow = glow(color)
        }
    }

    // Keep a changed speaker colour or exit cut in the same rendering style.
    // Ordinary word-pop titles retain their own fonts and animation curves.
    static func matches(_ title: TitleContent) -> Bool {
        guard title.fontName == "AvenirNext-Heavy", title.uppercase,
              title.animation.inDuration == pop, title.outline != nil, title.outlineWidth == 0.07 else {
            return false
        }
        if title.animation.inStyle == .wordSnap {
            return title.extrude != nil && title.extrudeOffsetX == 0.05 && title.extrudeOffsetY == 0.05
        }
        return title.animation.inStyle == .wordPop && title.shadow != nil && title.extrude == nil &&
            title.shadowRadius == 0 && title.shadowOffsetX == 0.05 && title.shadowOffsetY == 0.05
    }

    static func glows(_ title: TitleContent) -> Bool {
        if let glow = title.glow { return glow.alpha > 0 }
        return matches(title) && title.animation.inStyle == .wordPop && title.outline == palette[1]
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
        if let speaker, let chosen = style.speakerStyles.first(where: { $0.speaker == speaker }) {
            if let outline = chosen.outline { return outline }
            if let legacyInk = chosen.color { return legacyInk }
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

    /// Keep the stroke consistent for unassigned speakers, custom colours
    /// and old presets. Preserve words, keyframes and clip identity.
    static func finish(in project: inout Project, trackID: UUID, style: CaptionStyle) {
        guard matches(style.title),
              let t = project.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        for i in project.tracks[t].clips.indices {
            let clip = project.tracks[t].clips[i]
            guard var title = clip.title, matches(title) else { continue }
            let speaker = primary(in: title)
            apply(ink(speaker, style: style), to: &title)
            if let speaker, let custom = style.speakerStyles.first(where: { $0.speaker == speaker })?.glow {
                title.glow = custom
            }
            let cut = i + 1 < project.tracks[t].clips.count &&
                      project.tracks[t].clips[i + 1].start == clip.end &&
                      project.tracks[t].clips[i + 1].title != nil
            title.animation.outStyle = cut ? .none : .fade
            project.tracks[t].clips[i].title = title
        }
    }

    /// Keep the shared snap, shutter and exit curves. Only adjust the
    /// drawing clock at the edges of a frame, never the saved speech times.
    static func frame(_ title: TitleContent, at time: Time, clipDuration: Time,
                      wordClockOffset: Time = .zero, frameDuration: Time = .zero) -> TitleFrameState {
        guard matches(title) else {
            return title.layout(at: time, clipDuration: clipDuration, wordClockOffset: wordClockOffset)
        }
        let count = TitleContent.wordRanges(in: title.displayText).count
        guard count > 0, clipDuration > .zero else { return TitleFrameState(opacity: 0) }
        var drawing = title
        drawing.animation.inStyle = .wordSnap
        if drawing.words.count != count {
            // Text edited without new speech times. Give every word a
            // turn, even when the old fade filled the entire clip.
            drawing.words = (0..<count).map { i in
                let start = clipDuration.scaled(by: Double(i) / Double(count))
                let end = clipDuration.scaled(by: Double(i + 1) / Double(count))
                return TitleWord(text: "", start: wordClockOffset + start, duration: end - start)
            }
        }
        var last = Time.zero
        for index in drawing.words.indices {
            let original = drawing.words[index].start - wordClockOffset
            var start = original
            // Only the drawing clock snaps. A first word just inside the
            // opening frame and words on the final frame stay fully legible.
            if start >= .zero && start < clipDuration {
                if index == 0 && start < frameDuration { start = .zero }
                start = min(start, max(.zero, clipDuration - frameDuration))
                if start != original {
                    drawing.words[index].start = start + wordClockOffset
                    drawing.words[index].duration += original - start
                }
            }
            if start < clipDuration { last = max(last, start) }
        }
        // Never make the last word start halfway through a fade.
        drawing.animation.outDuration = min(title.animation.outDuration, clipDuration - last)
        return drawing.layout(at: time, clipDuration: clipDuration, wordClockOffset: wordClockOffset)
    }
}
