import Foundation

/// Writes a CMX 3600 edit decision list, the reverse of `EDLImporter`: the first video track and up to four audio
/// tracks, one event per clip with reel, channel, edit kind and source and record timecodes (record starting at
/// `ExchangeOptions.startHour`). Transitions are dissolves (or wipes) whose second line is the incoming clip,
/// fades dissolve from or to black (`BL`), speed is an `M2` line, and clip and file names and markers are
/// comments (`* FROM CLIP NAME:`, `* SOURCE FILE:`, `* LOC:`).
enum EDLExporter {
    static func write(_ context: inout ExchangeContext) -> String {
        var writer = Writer(context: context)
        let text = writer.document()
        context = writer.context
        return text
    }

    /// "01:00:00:00", or "01:00:00;00" with drop-frame numbering (29.97 and 59.94), which skips frame numbers 0 and 1
    /// (0–3 at 60) at the start of every minute but each tenth.
    static func timecode(_ frame: Int64, perSecond: Int64, drop: Bool) -> String {
        var n = max(0, frame)
        if drop {
            let skip = perSecond / 15
            let perTen = perSecond * 600 - skip * 9, perMinute = perSecond * 60 - skip
            let tens = n / perTen, rest = n % perTen
            n += skip * 9 * tens + (rest > skip ? skip * ((rest - skip) / perMinute) : 0)
        }
        let f = n % perSecond, s = n / perSecond
        func two(_ v: Int64) -> String { v < 10 ? "0\(v)" : "\(v)" }
        return "\(two(s / 3600 % 24)):\(two(s / 60 % 60)):\(two(s % 60))\(drop ? ";" : ":")\(two(f))"
    }

    struct Block { var start: Time; var order: Int; var lines: [String] }

    struct Writer {
        var context: ExchangeContext
        let rate: FrameRate
        let perSecond: Int64
        let drop: Bool
        let base: Int64
        var reels: [UUID: String] = [:]
        var takenReels: Set<String> = ["BL", "BLK", "BLACK", "AX"]

        init(context: ExchangeContext) {
            self.context = context
            rate = context.project.settings.frameRate
            perSecond = max(1, Int64(rate.framesPerSecond.rounded()))
            drop = rate.denominator == 1001 && perSecond % 30 == 0
            base = Int64(context.options.startHour) * (3600 * perSecond - (drop ? perSecond / 15 * 54 : 0))
        }

        var project: Project { context.project }

        func frames(_ t: Time) -> Int64 { Int64((Double(t.flicks) / Double(rate.frame.flicks)).rounded()) }
        func record(_ t: Time) -> String { EDLExporter.timecode(base + frames(t), perSecond: perSecond, drop: drop) }
        func source(_ t: Time) -> String { EDLExporter.timecode(frames(max(.zero, t)), perSecond: perSecond, drop: drop) }

        static func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }

        /// An event line, its number left as "###" until the events are in order.
        func line(reel: String, channel: String, kind: String, length: Int64?, _ codes: [String]) -> String {
            var duration = "   "
            if let length { let s = "\(min(999, max(0, length)))"; duration = String(repeating: "0", count: max(0, 3 - s.count)) + s }
            return "###  " + Self.pad(reel, 8) + " " + Self.pad(channel, 5) + " " + Self.pad(kind, 4) + " " + duration + " "
                + codes.joined(separator: " ")
        }

        /// Up to eight capitals and digits from the file's name, different for every file.
        mutating func reel(_ item: MediaItem) -> String {
            if let r = reels[item.id] { return r }
            let name = ((context.names[item.id] ?? item.name) as NSString).deletingPathExtension.uppercased()
            var stem = String(name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(Character.init))
            if stem.isEmpty { stem = "REEL" }
            stem = String(stem.prefix(8))
            var r = stem, n = 2
            while takenReels.contains(r) {
                let suffix = "\(n)"
                r = String(stem.prefix(8 - suffix.count)) + suffix
                n += 1
            }
            takenReels.insert(r)
            reels[item.id] = r
            return r
        }

        mutating func document() -> String {
            let tracks = context.timeline(project.tracks)
            let videos = tracks.indices.filter { tracks[$0].kind == .video }
            let audios = tracks.indices.filter { tracks[$0].kind == .audio }
            var blocks: [Block] = []
            if let v = videos.first { blocks += events(tracks, v, channel: "V", order: 0) }
            for v in videos.dropFirst() {
                for clip in tracks[v].clips { context.warnings.note("An EDL holds only the first video track; clips on others aren't in it", context.label(clip)) }
            }
            for (i, a) in audios.enumerated() {
                guard i < 4 else {
                    for clip in tracks[a].clips { context.warnings.note("An EDL holds four audio tracks at most; clips on the others aren't in it", context.label(clip)) }
                    continue
                }
                blocks += events(tracks, a, channel: i == 0 ? "A" : "A\(i + 1)", order: i + 1)
            }
            blocks.sort { ($0.start, $0.order) < ($1.start, $1.order) }
            for marker in project.markers {
                let note = "* LOC: \(record(marker.time)) \(Self.pad(Self.color(marker.color), 7)) \(marker.name)"
                if let i = blocks.lastIndex(where: { $0.start <= marker.time }) ?? (blocks.isEmpty ? nil : 0) {
                    blocks[i].lines.append(note)
                }
            }
            context.warnings.note("An EDL holds only cuts, dissolves and speed: titles, effects, volume, opacity and positions aren't in it", nil)

            var out = "TITLE: \(project.name.replacingOccurrences(of: "\n", with: " "))\n"
            out += drop ? "FCM: DROP FRAME\n" : "FCM: NON-DROP FRAME\n"
            for (i, block) in blocks.enumerated() {
                let number = i + 1 < 1000 ? String(repeating: "0", count: max(0, 3 - "\(i + 1)".count)) + "\(i + 1)" : "\(i + 1)"
                out += "\n"
                for l in block.lines { out += (l.hasPrefix("###") ? number + l.dropFirst(3) : Substring(l)) + "\n" }
            }
            return out
        }

        static func color(_ c: MarkerColor) -> String {
            switch c {
            case .red: return "RED"
            case .orange, .yellow: return "YELLOW"
            case .green: return "GREEN"
            case .blue: return "BLUE"
            case .purple: return "MAGENTA"
            }
        }

        /// Where in its file a clip is at a timeline time, reaching before or after the clip at its speed.
        func sourceTime(_ clip: Clip, at time: Time) -> Time {
            let speed = abs(context.averageSpeed(clip))
            return clip.sourceStart + (time - clip.start).scaled(by: speed)
        }

        mutating func events(_ tracks: [Track], _ t: Int, channel: String, order: Int) -> [Block] {
            let track = tracks[t]
            let played = context.transitions(tracks, track: t)
            var clips: [Clip] = []
            for clip in track.clips {
                guard let item = project.mediaItem(clip.mediaID) else { continue }
                switch item.kind {
                case .title: context.warnings.note("Titles aren't in an EDL", context.label(clip))
                case .adjustment: context.warnings.note("Adjustment layers aren't in the file", context.label(clip))
                default: clips.append(clip)
                }
            }
            var blocks: [Block] = []
            for (i, clip) in clips.enumerated() {
                let item = project.mediaItem(clip.mediaID)!
                context.use(item)
                if item.kind == .sequence { context.warnings.note("Compound clips are one source each in an EDL", context.label(clip)) }
                let previous = i > 0 ? clips[i - 1] : nil
                let next = i + 1 < clips.count ? clips[i + 1] : nil
                let into = played[clip.id].flatMap { $0.outgoing.id == previous?.id && previous?.end == clip.start ? $0 : nil }
                let outOf = next.flatMap { n in played[n.id].flatMap { $0.outgoing.id == clip.id && clip.end == n.start ? $0 : nil } }
                let fadeIn = into == nil && clip.fadeIn > .zero
                let fadeOut = outOf == nil && clip.fadeOut > .zero
                let recIn = into?.window.start ?? clip.start
                let recOut = outOf?.window.start ?? (fadeOut ? clip.end - clip.fadeOut : clip.end)
                guard recOut > recIn else { continue }
                let speed = context.averageSpeed(clip)
                var srcIn = sourceTime(clip, at: recIn)
                if srcIn < .zero {
                    context.warnings.note("A dissolve needs media from before a clip's start; the clip starts at its file's start instead", context.label(clip))
                    srcIn = .zero
                }
                let srcOut = srcIn + (recOut - recIn).scaled(by: abs(speed))
                let r = reel(item)
                var lines: [String] = []
                var notes: [String] = []
                if let into, let previous, let prevItem = project.mediaItem(previous.mediaID) {
                    let at = sourceTime(previous, at: recIn)
                    lines.append(line(reel: reel(prevItem), channel: channel, kind: "C", length: nil,
                                      [source(at), source(at), record(recIn), record(recIn)]))
                    var kind = "D"
                    switch into.kind {
                    case .crossDissolve: break
                    case .wipeLeft, .wipeRight: kind = "W001"
                    default: context.warnings.note("Transitions other than dissolves and wipes are written as dissolves", context.label(clip))
                    }
                    lines.append(line(reel: r, channel: channel, kind: kind, length: frames(into.window.duration),
                                      [source(srcIn), source(srcOut), record(recIn), record(recOut)]))
                    notes.append("* FROM CLIP NAME: \(context.label(previous))")
                    notes.append("* TO CLIP NAME: \(context.label(clip))")
                } else if fadeIn {
                    lines.append(line(reel: "BL", channel: channel, kind: "C", length: nil,
                                      [source(.zero), source(.zero), record(recIn), record(recIn)]))
                    lines.append(line(reel: r, channel: channel, kind: "D", length: frames(clip.fadeIn),
                                      [source(srcIn), source(srcOut), record(recIn), record(recOut)]))
                    notes.append("* TO CLIP NAME: \(context.label(clip))")
                } else {
                    lines.append(line(reel: r, channel: channel, kind: "C", length: nil,
                                      [source(srcIn), source(srcOut), record(recIn), record(recOut)]))
                    notes.append("* FROM CLIP NAME: \(context.label(clip))")
                }
                if item.hasFile { notes.append("* SOURCE FILE: \(context.names[item.id] ?? item.name)") }
                if speed != 1 {
                    var fps = String(format: "%05.1f", abs(speed) * Double(perSecond))
                    if speed < 0 { fps = "-" + fps }
                    notes.append("M2   " + Self.pad(r, 8) + " " + fps + "                " + source(srcIn))
                }
                if channel == "V" || order > 0, track.kind == .video ? track.hidden : (track.muted || clip.muted) {
                    context.warnings.note("Hidden tracks and muted clips play in an EDL", context.label(clip))
                }
                blocks.append(Block(start: recIn, order: order, lines: lines + notes))
                if fadeOut {
                    let at = clip.end - clip.fadeOut
                    let s = sourceTime(clip, at: at)
                    var fadeLines = [line(reel: r, channel: channel, kind: "C", length: nil, [source(s), source(s), record(at), record(at)])]
                    fadeLines.append(line(reel: "BL", channel: channel, kind: "D", length: frames(clip.fadeOut),
                                          [source(.zero), source(clip.fadeOut), record(at), record(clip.end)]))
                    fadeLines.append("* FROM CLIP NAME: \(context.label(clip))")
                    blocks.append(Block(start: at, order: order, lines: fadeLines))
                }
            }
            if track.kind == .audio, track.volume != 1 || track.pan != 0 {
                context.warnings.note("Track volume and pan aren't in an EDL", track.name)
            }
            return blocks
        }
    }
}
