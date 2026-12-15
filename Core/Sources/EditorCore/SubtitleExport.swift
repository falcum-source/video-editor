import Foundation

// Captions as subtitle files (SRT, WebVTT) or a plain transcript, and as the samples of a soft subtitle track in a
// video file. Captions are title clips on a captions track (Captions.swift); here they are read back as cues.

/// The kind of text file the captions are written as.
public enum SubtitleFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case srt, webVTT, plainText

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .srt: return "SRT"
        case .webVTT: return "WebVTT"
        case .plainText: return "Plain text transcript"
        }
    }

    public var fileExtension: String {
        switch self {
        case .srt: return "srt"
        case .webVTT: return "vtt"
        case .plainText: return "txt"
        }
    }
}

/// One caption as a subtitle: its lines (split by "\n"), when it shows in the exported file, and its look.
public struct SubtitleCue: Hashable, Sendable {
    public var text: String
    public var range: TimeRange
    /// The title's look, kept for formats that can carry some of it; nil when styling is stripped.
    public var style: TitleContent?
    /// Where the caption sits: the clip's `transform.y` (frame heights down from the centre).
    public var verticalPosition: Double
    /// Who says it, when the words have a speaker and `SubtitleOptions.speakerNames` names them: WebVTT writes it
    /// as a voice (`<v Name>`).
    public var speaker: String?

    public init(text: String, range: TimeRange, style: TitleContent? = nil, verticalPosition: Double = 0.38,
                speaker: String? = nil) {
        self.text = text; self.range = range; self.style = style; self.verticalPosition = verticalPosition
        self.speaker = speaker
    }
}

/// Which captions, and how: the track (nil: the top captions track), whether the look is kept, and the part of
/// the timeline (cues are cut to it and timed from its start, as the exported video is).
public struct SubtitleOptions: Hashable, Sendable {
    public var trackID: UUID?
    public var keepStyling: Bool
    public var range: ExportRange
    /// Added to every cue after the range's start is taken off (e.g. a video that starts with a slate).
    public var offset: Time
    /// Speakers' names (by the index on the captions' words), for WebVTT voices; empty for none.
    public var speakerNames: [Int: String]

    public init(trackID: UUID? = nil, keepStyling: Bool = false, range: ExportRange = .whole, offset: Time = .zero,
                speakerNames: [Int: String] = [:]) {
        self.trackID = trackID; self.keepStyling = keepStyling; self.range = range; self.offset = offset
        self.speakerNames = speakerNames
    }
}

extension Track {
    /// A video track that holds captions: named "Captions" (as `addCaptions` names it, also "Captions 2"…) with at
    /// least one title clip.
    public var isCaptions: Bool {
        kind == .video && name.lowercased().hasPrefix("captions") && clips.contains { $0.title != nil }
    }
}

extension Project {
    /// The tracks with captions, top one first.
    public var captionTracks: [Track] { tracks.filter(\.isCaptions).reversed() }

    /// Every video track with title clips, top one first: what a subtitle export can be made from (a captions
    /// track, or titles the user typed).
    public var subtitleSourceTracks: [Track] {
        tracks.filter { $0.kind == .video && $0.clips.contains { $0.title != nil } }.reversed()
    }

    /// The same project with its captions tracks hidden: an export without burned-in captions.
    public func hidingCaptions() -> Project {
        var copy = self
        for i in copy.tracks.indices where copy.tracks[i].isCaptions { copy.tracks[i].hidden = true }
        return copy
    }

    /// The captions of a track as cues, in time order, cut to the range and timed from its start (plus the
    /// offset). Title clips with no words are left out. Empty when the track has no titles or isn't there.
    public func subtitleCues(_ options: SubtitleOptions = SubtitleOptions()) -> [SubtitleCue] {
        guard let window = options.range.resolve(in: self) else { return [] }
        return subtitleCues(trackID: options.trackID, keepStyling: options.keepStyling, window: window,
                            shift: options.offset - window.start, speakerNames: options.speakerNames)
    }

    /// Cues in timeline time (not moved): for a soft subtitle track, whose samples sit on the timeline's clock.
    public func subtitleCues(trackID: UUID?, keepStyling: Bool, window: TimeRange, shift: Time = .zero,
                             speakerNames: [Int: String] = [:]) -> [SubtitleCue] {
        let track: Track?
        if let trackID { track = tracks.first { $0.id == trackID } } else { track = captionTracks.first }
        guard let track else { return [] }
        var out: [SubtitleCue] = []
        for clip in track.clips {
            guard let title = clip.title else { continue }
            let start = max(clip.start, window.start), end = min(clip.end, window.end)
            guard end > start else { continue }
            let text = SubtitleWriter.cleanLines(keepStyling ? title.displayText : title.text)
            guard !text.isEmpty else { continue }
            let y = clip.transform.y.isFinite ? clip.transform.y : 0
            let speaker = speakerNames.isEmpty ? nil : Project.mainSpeaker(title.words.map {
                TranscribedWord(text: $0.text, start: $0.start, duration: $0.duration, speaker: $0.speaker)
            }).flatMap { speakerNames[$0] }
            out.append(SubtitleCue(text: text, range: TimeRange(start: start + shift, end: end + shift),
                                   style: keepStyling ? title : nil, verticalPosition: y, speaker: speaker))
        }
        return out.sorted { $0.range.start < $1.range.start }
    }

    /// Cues straight from heard words, cut by exactly the rules auto captions use (`timedCaptionLines`), so a
    /// subtitle file made without a captions track matches the captions the same words would give.
    public static func subtitleCues(words: [TranscribedWord], style: CaptionStyle = CaptionStyle(), frameRate: FrameRate,
                                    speakerNames: [Int: String] = [:]) -> [SubtitleCue] {
        timedCaptionLines(words, style: style, frameRate: frameRate).map { caption in
            SubtitleCue(text: SubtitleWriter.cleanLines(caption.text), range: caption.range, style: nil,
                        verticalPosition: style.verticalPosition,
                        speaker: mainSpeaker(caption.words).flatMap { speakerNames[$0] })
        }
    }

    /// The captions as the text of a subtitle file.
    public func subtitleText(format: SubtitleFormat, options: SubtitleOptions = SubtitleOptions()) -> String {
        SubtitleWriter.text(subtitleCues(options), format: format)
    }
}

/// Writes cues as SRT, WebVTT or a transcript. Times are rounded to the millisecond; a cue never ends before it
/// starts.
public enum SubtitleWriter {
    public static func text(_ cues: [SubtitleCue], format: SubtitleFormat) -> String {
        switch format {
        case .srt: return srt(cues)
        case .webVTT: return webVTT(cues)
        case .plainText: return transcript(cues)
        }
    }

    // MARK: SRT

    /// Numbered cues, "00:01:02,345 --> 00:01:04,000", the lines, a blank line. With styling: bold emphasised
    /// words and a font colour other than white, and `<`, `>` and `&` written as entities so players don't read
    /// them as tags.
    public static func srt(_ cues: [SubtitleCue]) -> String {
        var out = ""
        for (i, cue) in cues.enumerated() {
            let (start, end) = milliseconds(cue.range)
            out += "\(i + 1)\n\(timestamp(start, separator: ",")) --> \(timestamp(end, separator: ","))\n"
            if let style = cue.style {
                var body = emphasised(cue.text, style: style, escape: escapeTags, bold: ("<b>", "</b>"))
                if let hex = hexColor(style.color), hex != "#FFFFFF" { body = "<font color=\"\(hex)\">\(body)</font>" }
                out += body
            } else {
                out += cue.text
            }
            out += "\n\n"
        }
        return out
    }

    // MARK: WebVTT

    /// "WEBVTT", then cues "00:01:02.345 --> 00:01:04.000". `<`, `>` and `&` are always escaped (the format
    /// requires it). With styling: a STYLE block with a class for each text colour, bold emphasised words, and the
    /// caption's place (`line`) and alignment as cue settings.
    public static func webVTT(_ cues: [SubtitleCue]) -> String {
        var out = "WEBVTT\n\n"
        let colors = Array(Set(cues.compactMap { $0.style.flatMap { hexColor($0.color) } })).sorted()
            .filter { $0 != "#FFFFFF" }
        if !colors.isEmpty {
            out += "STYLE\n"
            for hex in colors { out += "::cue(.\(colorClass(hex))) { color: \(hex); }\n" }
            out += "\n"
        }
        for (i, cue) in cues.enumerated() {
            let (start, end) = milliseconds(cue.range)
            out += "\(i + 1)\n\(timestamp(start, separator: ".")) --> \(timestamp(end, separator: "."))"
            if let style = cue.style {
                // transform.y is frame heights from the centre: 0 is the middle (50%), 0.5 the bottom edge.
                let line = Int(((0.5 + cue.verticalPosition) * 100).rounded()).bounded(0, 100)
                let align: String
                switch style.alignment {
                case .leading: align = "start"
                case .center: align = "center"
                case .trailing: align = "end"
                }
                out += " line:\(line)% align:\(align)"
            }
            out += "\n"
            if let name = cue.speaker?.replacingOccurrences(of: "\n", with: " "), !name.isEmpty {
                out += "<v \(escapeVTT(name))>"
            }
            if let style = cue.style {
                var body = emphasised(cue.text, style: style, escape: escapeVTT, bold: ("<b>", "</b>"))
                if let hex = hexColor(style.color), hex != "#FFFFFF" { body = "<c.\(colorClass(hex))>\(body)</c>" }
                out += body
            } else {
                out += escapeVTT(cue.text)
            }
            out += "\n\n"
        }
        return out
    }

    // MARK: Transcript

    /// The words alone: each caption's lines joined, captions run on in a paragraph, and a new paragraph after a
    /// pause of two seconds or more.
    public static func transcript(_ cues: [SubtitleCue], paragraphGap: Time = Time(seconds: 2)) -> String {
        var paragraphs: [[String]] = []
        var lastEnd: Time?
        for cue in cues {
            let line = cue.text.split(separator: "\n").joined(separator: " ")
            if let lastEnd, cue.range.start - lastEnd < paragraphGap, !paragraphs.isEmpty {
                paragraphs[paragraphs.count - 1].append(line)
            } else {
                paragraphs.append([line])
            }
            lastEnd = cue.range.end
        }
        guard !paragraphs.isEmpty else { return "" }
        return paragraphs.map { $0.joined(separator: " ") }.joined(separator: "\n\n") + "\n"
    }

    // MARK: Helpers

    /// "HH:MM:SS,mmm" (SRT) or "HH:MM:SS.mmm" (WebVTT).
    public static func timestamp(_ milliseconds: Int64, separator: String) -> String {
        let ms = max(0, milliseconds)
        let h = ms / 3_600_000, m = ms / 60_000 % 60, s = ms / 1000 % 60, f = ms % 1000
        return String(format: "%02lld:%02lld:%02lld", h, m, s) + separator + String(format: "%03lld", f)
    }

    /// The cue's start and end in whole milliseconds (rounded), the end at least 1 ms after the start.
    static func milliseconds(_ range: TimeRange) -> (Int64, Int64) {
        let perMs = Double(Time.perSecond) / 1000
        let start = max(0, Int64((Double(range.start.flicks) / perMs).rounded()))
        let end = max(start + 1, Int64((Double(range.end.flicks) / perMs).rounded()))
        return (start, end)
    }

    /// Lines without blanks: a blank line would end the cue early in SRT and WebVTT. Carriage returns and tabs
    /// become plain line breaks and spaces.
    static func cleanLines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static func escapeVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func escapeTags(_ text: String) -> String { escapeVTT(text) }

    /// The text with emphasised words (as the title marks them) wrapped in bold; every piece escaped.
    static func emphasised(_ text: String, style: TitleContent, escape: (String) -> String,
                           bold: (open: String, close: String)) -> String {
        let ranges = TitleContent.wordRanges(in: text)
        // The emphasis is worked out on the words as typed, which match the drawn ones one for one.
        let emphasis = style.emphasis(count: ranges.count)
        var out = ""
        var cursor = text.startIndex
        for (i, range) in ranges.enumerated() {
            out += escape(String(text[cursor..<range.lowerBound]))
            let word = escape(String(text[range]))
            out += emphasis[i] ? bold.open + word + bold.close : word
            cursor = range.upperBound
        }
        out += escape(String(text[cursor...]))
        return out
    }

    /// "#RRGGBB" of an opaque-enough colour; nil when it is mostly see-through.
    static func hexColor(_ color: RGBA) -> String? {
        let c = color.clamped()
        guard c.alpha >= 0.5 else { return nil }
        func byte(_ v: Double) -> Int { Int((v * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(c.red), byte(c.green), byte(c.blue))
    }

    static func colorClass(_ hex: String) -> String { "c" + hex.dropFirst().lowercased() }
}

private extension Int {
    func bounded(_ low: Int, _ high: Int) -> Int { Swift.min(Swift.max(self, low), high) }
}
