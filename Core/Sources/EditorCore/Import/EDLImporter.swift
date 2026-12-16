import Foundation

/// Reads a CMX 3600 edit decision list: one line per edit, with the source reel, the tracks it is on, the kind of
/// edit (cut, dissolve, wipe) and four timecodes (source in and out, record in and out). It names clips and
/// timecodes only, so the files' places are timecodes (`ImportedMedia.sourceTimesAreTimecode`).
enum EDLImporter {
    struct Event {
        var number: String
        var reel: String
        var video: Bool
        var audio: [Int]
        /// "C", "D", "W012", "K"…
        var kind: String
        var transition: Int64
        var source: (Int64, Int64)
        var record: (Int64, Int64)
        var clipName: String?
        var sourceFile: String?
        var speed: Double?
    }

    static func isTimecode<S: StringProtocol>(_ s: S) -> Bool {
        let parts = s.split(whereSeparator: { $0 == ":" || $0 == ";" || $0 == "." })
        return parts.count == 4 && parts.allSatisfy { $0.count == 2 && $0.allSatisfy(\.isNumber) }
    }

    static func isEventLine(_ line: String) -> Bool {
        let t = line.split(whereSeparator: \.isWhitespace)
        return t.count >= 8 && t[0].allSatisfy(\.isNumber) && t.suffix(4).allSatisfy { isTimecode($0) }
    }

    /// Frames counted from 00:00:00:00. Drop-frame timecode skips frame numbers 0 and 1 (0–3 at 60) each minute
    /// except every tenth, so that it keeps up with the clock at 29.97.
    static func frames(_ tc: Substring, perSecond: Int64, drop: Bool) -> Int64 {
        let p = tc.split(whereSeparator: { $0 == ":" || $0 == ";" || $0 == "." }).compactMap { Int64($0) }
        guard p.count == 4 else { return 0 }
        let (h, m, s, f) = (p[0], p[1], p[2], p[3])
        var n = ((h * 60 + m) * 60 + s) * perSecond + f
        if drop {
            let skipped = perSecond / 15, minutes = h * 60 + m
            n -= skipped * (minutes - minutes / 10)
        }
        return n
    }

    static func read(_ data: Data, name: String, frameRate given: FrameRate?) throws -> ImportBuilder {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ImportError.unreadable("not a text file")
        }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var title = name
        var dropFrame = false
        var highestFrame: Int64 = 0
        for line in lines {
            if line.uppercased().hasPrefix("TITLE:") {
                let t = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { title = t }
            }
            if line.uppercased().hasPrefix("FCM:") { dropFrame = dropFrame || !line.uppercased().contains("NON") }
            if isEventLine(line) {
                for tc in line.split(whereSeparator: \.isWhitespace).suffix(4) {
                    if tc.contains(";") { dropFrame = true }
                    highestFrame = max(highestFrame, Int64(tc.suffix(2)) ?? 0)
                }
            }
        }
        var warnings: [String] = []
        let rate: FrameRate
        if let given {
            rate = given
        } else if dropFrame {
            rate = highestFrame >= 30 ? .ntsc60 : .ntsc30
        } else {
            rate = highestFrame >= 30 ? .fps60 : highestFrame >= 25 ? .fps30 : highestFrame >= 24 ? .fps25 : .fps24
            warnings.append("An EDL doesn't say its frame rate; \(rate.numerator) frames per second was assumed from its timecodes. If that is wrong, import it again with the right rate.")
        }
        let perSecond = max(1, Int64(rate.framesPerSecond.rounded()))
        let drop = dropFrame && rate.denominator == 1001 && perSecond % 30 == 0

        // Events, with the notes under each.
        var events: [Event] = []
        var lineNumber = 0
        var lastNumber = ""
        var linesInEvent = 0
        for line in lines {
            lineNumber += 1
            let t = line.split(whereSeparator: \.isWhitespace)
            if isEventLine(line) {
                let tcs = t.suffix(4).map { frames($0, perSecond: perSecond, drop: drop) }
                let kind = String(t[3]).uppercased()
                var transition: Int64 = 0
                if t.count >= 9, let n = Int64(t[4]) { transition = n }
                let (video, audio) = channels(String(t[2]))
                events.append(Event(number: String(t[0]), reel: String(t[1]), video: video, audio: audio, kind: kind,
                                    transition: transition, source: (tcs[0], tcs[1]), record: (tcs[2], tcs[3])))
                linesInEvent = String(t[0]) == lastNumber ? linesInEvent + 1 : 1
                lastNumber = String(t[0])
            } else if line.hasPrefix("*"), !events.isEmpty {
                let note = line.dropFirst().trimmingCharacters(in: .whitespaces)
                let upper = note.uppercased()
                func after(_ prefix: String) -> String { note.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
                if upper.hasPrefix("FROM CLIP NAME:") {
                    // In a dissolve the first line is the clip going out.
                    let i = linesInEvent >= 2 ? events.count - 2 : events.count - 1
                    events[i].clipName = after("FROM CLIP NAME:")
                } else if upper.hasPrefix("TO CLIP NAME:") {
                    events[events.count - 1].clipName = after("TO CLIP NAME:")
                } else if upper.hasPrefix("SOURCE FILE:") {
                    events[events.count - 1].sourceFile = after("SOURCE FILE:")
                } else if upper.hasPrefix("CLIP NAME:") {
                    events[events.count - 1].clipName = after("CLIP NAME:")
                }
            } else if t.first == "M2", t.count >= 3, !events.isEmpty, let fps = Double(t[2]) {
                // Motion: the reel plays at this many frames per second.
                if let i = events.lastIndex(where: { $0.reel == t[1] }) { events[i].speed = fps / Double(perSecond)
                if events[i].speed?.isFinite != true { events[i].speed = nil } }
            }
        }
        guard !events.isEmpty else { throw ImportError.noSequence }
        // An event without a clip name uses the name another event gave its reel.
        var reelNames: [String: String] = [:]
        for e in events { if let n = e.clipName, reelNames[e.reel] == nil { reelNames[e.reel] = n } }
        for i in events.indices where events[i].clipName == nil { events[i].clipName = reelNames[events[i].reel] }

        var settings = ProjectSettings(sizeChosen: true)  // the file's own size, not a default
        settings.frameRate = rate
        var builder = ImportBuilder(name: title, settings: settings)
        for w in warnings { builder.warn(w) }
        builder.mergeChannelCopies = true
        builder.videoClipsSilent = true
        builder.warn("An EDL holds only cuts and transitions: titles, effects, volume and opacity aren't in it.")

        // Record times usually start at 01:00:00:00: the timeline starts at the hour the first edit is in.
        // A drop-frame hour skips 2 (or 4) frame numbers in 54 of its 60 minutes.
        let hour = 3600 * perSecond - (drop ? perSecond / 15 * 54 : 0)
        let first = events.map(\.record.0).min() ?? 0
        let baseFrames = first / hour * hour

        let black: Set<String> = ["BL", "BLK", "BLACK"]
        var previousReel: [Int: String] = [:]   // by line index: the reel of the line before in the same event
        for (i, e) in events.enumerated() where i > 0 && events[i - 1].number == e.number { previousReel[i] = events[i - 1].reel }
        for (i, e) in events.enumerated() {
            let label = "\u{201C}\(e.clipName ?? e.reel)\u{201D} (event \(e.number))"
            if e.kind.hasPrefix("K") {
                builder.warn("The key at event \(e.number) wasn't brought in.")
                continue
            }
            guard e.video || !e.audio.isEmpty else { continue }
            let recordIn = e.record.0 - baseFrames, length = e.record.1 - e.record.0
            let isTransition = (e.kind.hasPrefix("D") || e.kind.hasPrefix("W")) && e.transition > 0
            let kind: TransitionKind = e.kind.hasPrefix("W") ? .wipeLeft : .crossDissolve
            if e.kind.hasPrefix("W") { builder.warn("Wipes were brought in as a left wipe.") }
            let fromBlack = previousReel[i].map { black.contains($0.uppercased()) } ?? false
            if black.contains(e.reel.uppercased()) {
                // A dissolve to black: the clip before plays on through it and fades out.
                if isTransition { extendPrevious(&builder, e, at: recordIn, by: e.transition, rate: rate, fadeOut: true) }
                continue
            }
            guard length > 0 else { continue }
            let key = mediaKey(&builder, e)
            var raw = ImportBuilder.RawClip(media: key, name: label, start: ImportTime.frames(recordIn, rate),
                                            duration: ImportTime.frames(length, rate),
                                            sourceStart: ImportTime.frames(e.source.0, rate), speed: ImportTime.speed(e.speed ?? 1))
            if e.speed == nil, e.source.1 > e.source.0, e.source.1 - e.source.0 != length {
                raw.speed = ImportTime.speed(Double(e.source.1 - e.source.0) / Double(length))
            }
            // A negative speed plays backwards, from the same source in (as the exporter writes it).
            raw.reversed = (e.speed ?? 1) < 0
            if isTransition {
                let d = min(e.transition, length)
                if !fromBlack, extendPrevious(&builder, e, at: recordIn, by: d / 2, rate: rate, fadeOut: false) {
                    // The cut goes in the middle of the dissolve, where this editor centres its transitions.
                    let half = ImportTime.frames(d / 2, rate)
                    raw.start += half
                    raw.duration -= half
                    raw.sourceStart += half.scaled(by: abs(raw.speed))
                    raw.transitionIn = Transition(kind: kind, duration: ImportTime.frames(d, rate))
                } else {
                    raw.fadeIn = ImportTime.frames(d, rate)
                }
            }
            if e.video { builder.add(raw, video: 0) }
            for channel in e.audio { builder.add(raw, audio: channel - 1) }
        }
        return builder
    }

    /// "V", "A", "A2", "AA", "B" (picture and first sound), "AA/V", "A1/A2"…
    static func channels(_ field: String) -> (video: Bool, audio: [Int]) {
        let s = field.uppercased()
        if s == "B" { return (true, [1]) }
        if s == "NONE" { return (false, []) }
        var audio: [Int] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "A" {
                var j = i + 1, digits = ""
                while j < chars.count, chars[j].isNumber { digits.append(chars[j]); j += 1 }
                audio.append(Int(digits) ?? (audio.contains(1) ? 2 : 1))
                i = j
            } else { i += 1 }
        }
        return (s.contains("V"), Array(Set(audio)).sorted())
    }

    static func mediaKey(_ builder: inout ImportBuilder, _ e: Event) -> String {
        let name = e.clipName ?? e.sourceFile.map { ($0 as NSString).lastPathComponent } ?? e.reel
        let key = "edl:" + (e.sourceFile ?? name)
        if !builder.hasMedia(key) {
            var d = ImportBuilder.MediaDraft(key: key, name: name, path: e.sourceFile ?? "")
            d.reel = e.reel
            d.sourceTimesAreTimecode = true
            if ImportBuilder.looksLikeImage(e.sourceFile ?? name) { d.kind = .image }
            builder.addMedia(d)
        }
        return key
    }

    /// Lengthens the clip that ends where a dissolve starts, on every track the dissolve is on, so it plays into
    /// the dissolve. Whether there was one.
    @discardableResult
    static func extendPrevious(_ builder: inout ImportBuilder, _ e: Event, at recordIn: Int64, by frames: Int64,
                               rate: FrameRate, fadeOut: Bool) -> Bool {
        let at = ImportTime.frames(recordIn, rate), by = ImportTime.frames(frames, rate)
        var found = false
        func extend(_ track: inout ImportBuilder.TrackDraft?) {
            guard let i = track?.clips.lastIndex(where: { $0.start + $0.duration == at }) else { return }
            track!.clips[i].duration += by
            if fadeOut { track!.clips[i].fadeOut = by }
            found = true
        }
        if e.video { extend(&builder.video[0]) }
        for channel in e.audio { extend(&builder.audio[channel - 1]) }
        return found
    }
}
