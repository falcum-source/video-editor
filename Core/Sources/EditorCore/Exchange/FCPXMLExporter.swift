import Foundation

/// Writes FCPXML 1.10 (Final Cut Pro 10.6+, DaVinci Resolve), the reverse of `FCPXMLImporter`.
///
/// The first video track is the primary storyline: its clips in order with gaps between, transitions across the
/// cuts. Every other track hangs off it: a clip on its own as a connected clip, clips that touch (or have fades)
/// as a connected storyline, on lanes above (video tracks) or below (audio tracks) the primary one. A video clip
/// and its linked sound clip, when they match, are one clip with picture and sound. Times are exact fractions of
/// a second: on the timeline whole frames of the project's rate ("1001/30000s" steps at 29.97).
enum FCPXMLExporter {
    static func write(_ context: inout ExchangeContext) -> String {
        var writer = Writer(context: context)
        let text = writer.document()
        context = writer.context
        return text
    }

    /// An element of a storyline that connected clips and markers can hang off.
    final class Item {
        let el: XMLOut
        /// Its place on the timeline (whatever storyline it is in).
        let offset: Time
        let duration: Time
        /// The time in its own timeline at `offset` (its `start`).
        let localStart: Time
        var anchors: [XMLOut] = []
        var markers: [XMLOut] = []
        /// Written last (a title's text).
        var tail: [XMLOut] = []

        init(el: XMLOut, offset: Time, duration: Time, localStart: Time) {
            self.el = el; self.offset = offset; self.duration = duration; self.localStart = localStart
        }

        func local(_ time: Time) -> Time { localStart + (time - offset) }

        /// Connected items, then markers, then the rest, in the order the FCPXML DTD wants.
        func finish() {
            el.add(anchors)
            el.add(markers)
            el.add(tail)
        }
    }

    static let crossDissolveUID = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"
    static let basicTitleUID = ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"
    static let audioCrossfadeUID = "FFAudioTransition"

    struct Writer {
        var context: ExchangeContext
        let rate: FrameRate
        var formats: [XMLOut] = [], assets: [XMLOut] = [], effects: [XMLOut] = [], sequences: [XMLOut] = []
        var next = 1
        var formatIDs: [String: String] = [:]
        var assetIDs: [UUID: String] = [:]
        var sequenceIDs: [String: String] = [:]
        var effectIDs: [String: String] = [:]
        var styles = 0
        var sequenceFormat = ""
        /// How far into each file the clips play (an asset is at least that long).
        var usedEnd: [UUID: Time] = [:]

        init(context: ExchangeContext) {
            self.context = context
            rate = context.project.settings.frameRate
            for clip in context.project.everyClip {
                usedEnd[clip.mediaID] = max(usedEnd[clip.mediaID] ?? .zero, clip.sourceStart + clip.sourceDuration)
            }
        }

        var project: Project { context.project }

        var dropFrame: Bool { rate.denominator == 1001 && Int64(rate.framesPerSecond.rounded()) % 30 == 0 }

        mutating func newID() -> String {
            defer { next += 1 }
            return "r\(next)"
        }

        // MARK: The document

        mutating func document() -> String {
            let settings = project.settings
            sequenceFormat = format(width: settings.width, height: settings.height, rate: rate)
            let tracks = context.timeline(project.tracks)
            let markerEnd = project.markers.map { $0.time + rate.frame }.max() ?? .zero
            let (spine, length) = storyline(tracks, markers: project.markers, minimumEnd: markerEnd)

            let root = XMLOut("fcpxml", [("version", "1.10")])
            let resources = root.element("resources")
            resources.add(formats)
            resources.add(effects)
            resources.add(assets)
            resources.add(sequences)
            let event = root.element("library").element("event", [("name", project.name)])
            let proj = event.element("project", [("name", project.name)])
            let seq = proj.element("sequence", sequenceAttributes(length))
            seq.add(spine)
            return root.document(doctype: "fcpxml")
        }

        func sequenceAttributes(_ length: Time) -> [(String, String)] {
            [("format", sequenceFormat), ("duration", t(length)), ("tcStart", "0s"), ("tcFormat", dropFrame ? "DF" : "NDF"),
             ("audioLayout", "stereo"), ("audioRate", "48k")]
        }

        // MARK: Time

        /// A time as FCPXML writes it: whole frames as frames × the frame duration ("2002/30000s" at 29.97), else
        /// the exact fraction of a second.
        func t(_ time: Time) -> String {
            let f = rate.frame.flicks
            if time.flicks == 0 { return "0s" }
            let exactRate = f * rate.numerator == Time.perSecond * rate.denominator
            if exactRate, time.flicks % f == 0 {
                let frames = time.flicks / f
                let (num, overflow) = frames.multipliedReportingOverflow(by: rate.denominator)
                if !overflow {
                    if num % rate.numerator == 0 { return "\(num / rate.numerator)s" }
                    return "\(num)/\(rate.numerator)s"
                }
            }
            func gcd(_ a: Int64, _ b: Int64) -> Int64 { b == 0 ? abs(a) : gcd(b, a % b) }
            let g = gcd(time.flicks, Time.perSecond)
            let num = time.flicks / g, den = Time.perSecond / g
            return den == 1 ? "\(num)s" : "\(num)/\(den)s"
        }

        static func number(_ v: Double) -> String {
            let r = (v * 10_000).rounded() / 10_000
            if r == r.rounded(), abs(r) < 1e15 { return String(Int64(r)) }
            return String(r)
        }

        static func decibels(_ gain: Double) -> String {
            guard gain > 0.000_016 else { return "-96dB" }
            return number(min(12, 20 * log10(gain))) + "dB"
        }

        // MARK: Resources

        mutating func format(width: Int, height: Int, rate: FrameRate?) -> String {
            let key = "\(width)x\(height)@\(rate.map { "\($0.numerator)/\($0.denominator)" } ?? "-")"
            if let id = formatIDs[key] { return id }
            let id = newID()
            let f = XMLOut("format", [("id", id)])
            if let rate { f.set("frameDuration", "\(rate.denominator)/\(rate.numerator)s") } else { f.set("name", "FFVideoFormatRateUndefined") }
            if width > 0, height > 0 { f.set("width", "\(width)"); f.set("height", "\(height)") }
            f.set("colorSpace", "1-1-1 (Rec. 709)")
            formats.append(f)
            formatIDs[key] = id
            return id
        }

        mutating func effect(_ name: String, uid: String) -> String {
            if let id = effectIDs[uid] { return id }
            let id = newID()
            effects.append(XMLOut("effect", [("id", id), ("name", name), ("uid", uid)]))
            effectIDs[uid] = id
            return id
        }

        static func hasAudio(_ item: MediaItem) -> Bool {
            item.kind == .audio || ((item.kind == .video || item.kind == .sequence) && item.hasAudio)
        }

        mutating func asset(_ item: MediaItem) -> String {
            if let id = assetIDs[item.id] { return id }
            context.use(item)
            let id = newID()
            let a = XMLOut("asset", [("id", id), ("name", item.name), ("start", "0s")])
            let image = item.kind == .image
            a.set("duration", image ? "0s" : t(max(item.duration, usedEnd[item.id] ?? .zero)))
            if item.kind == .video || image {
                a.set("hasVideo", "1")
                a.set("format", format(width: item.width, height: item.height, rate: image ? nil : (item.frameRate ?? rate)))
                a.set("videoSources", "1")
            }
            if Self.hasAudio(item) {
                a.set("hasAudio", "1")
                let widths = item.exchangeChannelCounts
                a.set("audioSources", String(widths.count))
                a.set("audioChannels", String(widths.reduce(0, +)))
                if item.audioStreamCount > 1, item.audioStreams?.contains(where: { !(1...64).contains($0.channels) }) == true {
                    context.warnings.note("Unknown microphone widths are written as mono. Check channel assignments", item.name)
                }
                a.set("audioRate", "48000")
            }
            a.add(XMLOut("media-rep", [("kind", "original-media"), ("src", context.mediaURL(item))]))
            assets.append(a)
            assetIDs[item.id] = id
            return id
        }

        /// A nested sequence (for a multicam clip: its angle in use) as a `media` resource holding a sequence.
        mutating func sequenceMedia(_ clip: Clip, tracks: [Track], name: String) -> String {
            let key = clip.mediaID.uuidString + (clip.multicamAngle.map { "#\($0)" } ?? "")
            if let id = sequenceIDs[key] { return id }
            let id = newID()
            sequenceIDs[key] = id
            let (spine, length) = storyline(context.timeline(tracks, nested: true), markers: [], minimumEnd: .zero)
            let m = XMLOut("media", [("id", id), ("name", name)])
            m.element("sequence", sequenceAttributes(length)).add(spine)
            // After the sequences it holds, so every resource is described before it is used.
            sequences.append(m)
            return id
        }

        // MARK: Storylines

        /// A whole timeline as a spine: the first video track as the primary storyline (gaps filling it out to
        /// `minimumEnd` and the timeline's end), every other track connected to it.
        mutating func storyline(_ tracks: [Track], markers: [Marker], minimumEnd: Time) -> (XMLOut, Time) {
            let videos = tracks.indices.filter { tracks[$0].kind == .video }
            let audios = tracks.indices.filter { tracks[$0].kind == .audio }
            // A picture and its sound, alike in every way, become one clip.
            var partners: [UUID: (clip: Clip, track: Track)] = [:]
            var taken = Set<UUID>()
            for v in videos {
                for clip in tracks[v].clips {
                    // A combined picture and sound clip loses the source choice
                    // when the other microphones have their own connected lanes.
                    guard clip.isEnabled, !tracks[v].hidden, let link = clip.linkID,
                          (project.mediaItem(clip.mediaID)?.audioStreamCount ?? 0) <= 1 else { continue }
                    for a in audios where !tracks[a].muted && tracks[a].volume > 0 {
                        if let sound = tracks[a].clips.first(where: {
                            $0.isEnabled && $0.audioStreamIndex == 0 && $0.linkID == link && $0.mediaID == clip.mediaID
                                && !$0.muted && !taken.contains($0.id)
                                && $0.start == clip.start && $0.duration == clip.duration && $0.sourceStart == clip.sourceStart
                                && $0.speed == clip.speed && $0.reversed == clip.reversed && $0.freeze == clip.freeze
                                && $0.speedRamp == clip.speedRamp
                        }) {
                            partners[clip.id] = (sound, tracks[a])
                            taken.insert(sound.id)
                            break
                        }
                    }
                }
            }
            let end = max(tracks.map(\.end).max() ?? .zero, minimumEnd)
            let spine = XMLOut("spine")
            var primary: [Item] = []
            var all: [Item] = []
            if let v = videos.first {
                buildStory(tracks[v].clips, track: tracks[v], kind: .video, played: context.transitions(tracks, track: v),
                           partners: partners, shift: .zero, from: .zero, to: end, lane: nil, into: spine, items: &primary)
            } else if end > .zero {
                primary.append(gap(at: .zero, length: end, shift: .zero, into: spine))
            }
            all += primary

            func cover(_ time: Time) -> Item? {
                primary.last { $0.offset <= time } ?? primary.first
            }
            func connect(_ index: Int, lane: Int) {
                let track = tracks[index]
                let clips = track.clips.filter { !taken.contains($0.id) }
                guard !clips.isEmpty else { return }
                let played = context.transitions(tracks, track: index)
                var runs: [[Clip]] = []
                for clip in clips {
                    if let last = runs.last?.last, last.end == clip.start { runs[runs.count - 1].append(clip) } else { runs.append([clip]) }
                }
                for run in runs {
                    guard let parent = cover(run[0].start) else { continue }
                    let shift = parent.local(run[0].start) - run[0].start
                    if run.count == 1, run[0].fadeIn == .zero, run[0].fadeOut == .zero {
                        if let item = element(run[0], track: track, kind: track.kind, partner: partners[run[0].id], shift: shift,
                                              lane: lane, fadeInByTransition: false, fadeOutByTransition: false) {
                            parent.anchors.append(item.el)
                            all.append(item)
                        }
                        continue
                    }
                    let story = XMLOut("spine", [("lane", "\(lane)"), ("offset", t(run[0].start + shift))])
                    var items: [Item] = []
                    buildStory(run, track: track, kind: track.kind, played: played, partners: partners, shift: shift,
                               from: run[0].start, to: nil, lane: nil, into: story, items: &items)
                    all += items
                    parent.anchors.append(story)
                }
            }
            for (i, v) in videos.enumerated().dropFirst() { connect(v, lane: i) }
            for (i, a) in audios.enumerated() { connect(a, lane: -(i + 1)) }

            for marker in markers {
                guard let parent = cover(marker.time) else { continue }
                let m: XMLOut
                if marker.color == .orange {
                    m = XMLOut("chapter-marker", [("start", t(parent.local(marker.time))), ("duration", t(rate.frame)),
                                                  ("value", marker.name), ("posterOffset", "0s")])
                } else {
                    m = XMLOut("marker", [("start", t(parent.local(marker.time))), ("duration", t(rate.frame)), ("value", marker.name)])
                    if marker.color == .red { m.set("completed", "0") }
                    if marker.color == .green { m.set("completed", "1") }
                }
                parent.markers.append(m)
            }
            for item in all { item.finish() }
            return (spine, end)
        }

        mutating func gap(at start: Time, length: Time, shift: Time, into container: XMLOut) -> Item {
            let el = XMLOut("gap", [("name", "Gap"), ("offset", t(start + shift)), ("start", t(start)), ("duration", t(length))])
            container.add(el)
            return Item(el: el, offset: start, duration: length, localStart: start)
        }

        mutating func transition(_ name: String, at start: Time, length: Time) -> XMLOut {
            let tr = XMLOut("transition", [("name", name), ("offset", t(start)), ("duration", t(length))])
            tr.add(XMLOut("filter-video", [("ref", effect("Cross Dissolve", uid: FCPXMLExporter.crossDissolveUID)),
                                           ("name", "Cross Dissolve")]))
            tr.add(XMLOut("filter-audio", [("ref", effect("Audio Crossfade", uid: FCPXMLExporter.audioCrossfadeUID)),
                                           ("name", "Audio Crossfade")]))
            return tr
        }

        /// Clips of one track in order, as the children of a storyline: gaps between them (from `from` to `to`),
        /// transitions across cuts, and fades as transitions from or to an empty spot where there is one.
        mutating func buildStory(_ clips: [Clip], track: Track, kind: TrackKind, played: [UUID: PlayedTransition],
                                 partners: [UUID: (clip: Clip, track: Track)], shift: Time, from: Time, to: Time?,
                                 lane: Int?, into container: XMLOut, items: inout [Item]) {
            var cursor = from
            var previous: Clip?
            for (i, clip) in clips.enumerated() {
                if clip.start > cursor {
                    items.append(gap(at: cursor, length: clip.start - cursor, shift: shift, into: container))
                    previous = nil
                }
                let nextTouches = i + 1 < clips.count && clips[i + 1].start == clip.end
                let into = played[clip.id].flatMap { p in previous?.end == clip.start ? p : nil }
                let fadeIn = into == nil && previous == nil && clip.fadeIn > .zero
                let fadeOut = !nextTouches && clip.fadeOut > .zero
                guard let item = element(clip, track: track, kind: kind, partner: partners[clip.id], shift: shift, lane: lane,
                                         fadeInByTransition: fadeIn, fadeOutByTransition: fadeOut) else {
                    // Left out: an empty spot instead.
                    items.append(gap(at: clip.start, length: clip.duration, shift: shift, into: container))
                    previous = nil
                    cursor = clip.end
                    continue
                }
                if let into {
                    var name = "Cross Dissolve"
                    if into.kind != .crossDissolve {
                        name = into.kind.title
                        context.warnings.note("Transitions other than cross dissolves are written as cross dissolves (named as before)", context.label(clip))
                    }
                    container.add(transition(name, at: into.window.start + shift, length: into.window.duration))
                } else if fadeIn {
                    container.add(transition("Cross Dissolve", at: clip.start + shift, length: clip.fadeIn))
                }
                container.add(item.el)
                items.append(item)
                if fadeOut {
                    container.add(transition("Cross Dissolve", at: clip.end - clip.fadeOut + shift, length: clip.fadeOut))
                }
                previous = clip
                cursor = clip.end
            }
            if let to, cursor < to { items.append(gap(at: cursor, length: to - cursor, shift: shift, into: container)) }
        }

        // MARK: Clips

        /// One clip as an `asset-clip`, `title` or `ref-clip` (not yet added anywhere); nil for what can't be
        /// written (an adjustment layer, media that is gone).
        mutating func element(_ clip: Clip, track: Track, kind: TrackKind, partner: (clip: Clip, track: Track)?,
                              shift: Time, lane: Int?, fadeInByTransition: Bool, fadeOutByTransition: Bool) -> Item? {
            let name = context.label(clip)
            guard let item = project.mediaItem(clip.mediaID) else { return nil }
            let el: XMLOut
            switch item.kind {
            case .video, .image, .audio:
                el = XMLOut("asset-clip", [("ref", asset(item))])
            case .title:
                el = XMLOut("title", [("ref", effect("Basic Title", uid: FCPXMLExporter.basicTitleUID))])
            case .sequence:
                guard let inner = context.sequenceTracks(of: clip) else { return nil }
                el = XMLOut("ref-clip", [("ref", sequenceMedia(clip, tracks: inner, name: item.name))])
            case .adjustment:
                context.warnings.note("Adjustment layers aren't in the file", name)
                return nil
            }
            if let lane { el.set("lane", "\(lane)") }
            el.set("offset", t(clip.start + shift))
            el.set("name", name)
            el.set("duration", t(clip.duration))
            if item.kind == .video || item.kind == .sequence {
                if kind == .audio { el.set("srcEnable", "audio") } else if partner == nil, Self.hasAudio(item) { el.set("srcEnable", "video") }
            }
            let hidden = kind == .video && track.hidden
            let unavailable = kind == .audio && clip.audioStreamIndex > 0 && clip.audioStreamIndex >= item.audioStreamCount
            if unavailable { context.warnings.note("Unavailable microphone silenced", name) }
            // The decibel floor is still audible at high gain. Keep a track
            // with its fader at zero silent independently of clip automation.
            let silent = kind == .audio && (track.muted || track.volume == 0 || clip.muted || unavailable)
            if hidden || silent || !clip.isEnabled {
                el.set("enabled", "0")
                context.warnings.note("Clips on hidden or muted tracks, and muted clips, are written as disabled clips", name)
            }

            let retimable = item.kind == .video || item.kind == .audio || item.kind == .sequence
            let localStart = timing(clip, el, retimable: retimable)

            if kind == .video { picture(clip, el, localStart: localStart, fadeIn: !fadeInByTransition, fadeOut: !fadeOutByTransition) }
            if kind == .audio || partner != nil {
                let sound = partner?.clip ?? clip
                let soundTrack = partner?.track ?? track
                volume(sound, fader: soundTrack.volume, el, localStart: localStart,
                       fadeIn: !fadeInByTransition, fadeOut: !fadeOutByTransition)
                if soundTrack.pan != 0 { context.warnings.note("Track pan isn't in the file", soundTrack.name) }
                context.noteUnsupported(sound, kind: .audio, rampsWritten: true, keyframesWritten: [.volume], easedKeyframesWritten: false)
            }
            if kind == .video {
                context.noteUnsupported(clip, kind: .video, rampsWritten: true, keyframesWritten: [.opacity],
                                        easedKeyframesWritten: false)
            }
            let result = Item(el: el, offset: clip.start, duration: clip.duration, localStart: localStart)
            if kind == .audio, item.audioStreamCount > 1 {
                let widths = item.exchangeChannelCounts
                var first = 1
                for (index, width) in widths.enumerated() {
                    let channels = (first..<(first + width)).map(String.init).joined(separator: ",")
                    let active = clip.playsAllAudioStreams || clip.audioStreamIndex == index
                    result.tail.append(XMLOut("audio-channel-source", [("srcCh", channels),
                        ("active", active ? "1" : "0"), ("enabled", active ? "1" : "0")]))
                    first += width
                }
            }
            if let title = clip.title { result.tail = titleText(title) }
            return result
        }

        /// `start` and, for a clip that isn't at normal speed, a `timeMap` from the clip's own time (0 at its start)
        /// to its media's. Gives the clip's own time at its start.
        mutating func timing(_ clip: Clip, _ el: XMLOut, retimable: Bool) -> Time {
            let plain = clip.speed == 1 && !clip.reversed && !clip.freeze && clip.speedRamp == nil
            guard retimable, !plain else {
                el.set("start", t(clip.sourceStart))
                return clip.sourceStart
            }
            el.set("start", "0s")
            let map = el.element("timeMap")
            var times: [Time] = [.zero, clip.duration]
            if clip.speedRamp != nil {
                // A ramp as many straight pieces: about four a second, on frames.
                let count = Int64(min(240, max(2, (clip.duration.seconds * 4).rounded(.up))))
                times = (0...count).map { k in
                    k == count ? clip.duration : rate.snap(Time(flicks: clip.duration.flicks / count * k))
                }
                times = times.reduce(into: []) { out, x in if out.last != x { out.append(x) } }
            }
            for x in times {
                map.element("timept", [("time", t(x)), ("value", t(max(.zero, clip.sourceTime(at: clip.start + x)))),
                                       ("interp", "linear")])
            }
            return .zero
        }

        /// Keyframes of one setting as a `keyframeAnimation`, at the clip's own times; nil when they can't be
        /// placed (a clip whose timing isn't a straight line).
        mutating func keyframes(_ list: [Keyframe], of clip: Clip, localStart: Time, value: (Double) -> String) -> XMLOut? {
            guard !list.isEmpty else { return nil }
            let animation = XMLOut("keyframeAnimation")
            for k in list {
                guard let at = context.timelineTime(of: k, in: clip) else {
                    context.warnings.note("Keyframes on clips with speed ramps, reversed or frozen aren't in the file", context.label(clip))
                    return nil
                }
                animation.element("keyframe", [("time", t(localStart + (at - clip.start))), ("value", value(k.value)),
                                               ("interp", "linear")])
            }
            return animation
        }

        mutating func picture(_ clip: Clip, _ el: XMLOut, localStart: Time, fadeIn: Bool, fadeOut: Bool) {
            let tr = clip.transform
            switch tr.fit {
            case .fill: el.element("adjust-conform", [("type", "fill")])
            case .original: el.element("adjust-conform", [("type", "none")])
            case .fit, .stretch: break
            }
            if tr.x != 0 || tr.y != 0 || tr.scale != 1 || tr.rotation != 0 {
                // Positions are in hundredths of the frame's height, y up; turns are anticlockwise.
                let w = Double(max(project.settings.width, 1)), h = Double(max(project.settings.height, 1))
                el.element("adjust-transform", [("position", "\(Self.number(tr.x * w / h * 100)) \(Self.number(-tr.y * 100))"),
                                                ("scale", "\(Self.number(tr.scale)) \(Self.number(tr.scale))"),
                                                ("rotation", Self.number(-tr.rotation))])
            }
            let animation = keyframes(clip.keyframes.opacity, of: clip, localStart: localStart) { Self.number($0) }
            let fades = (fadeIn && clip.fadeIn > .zero) || (fadeOut && clip.fadeOut > .zero)
            guard clip.opacity != 1 || animation != nil || fades else { return }
            let blend = el.element("adjust-blend", [("amount", Self.number(clip.opacity))])
            if animation != nil || fades {
                let param = blend.element("param", [("name", "amount")])
                if fadeIn, clip.fadeIn > .zero { param.element("fadeIn", [("type", "linear"), ("duration", t(clip.fadeIn))]) }
                if fadeOut, clip.fadeOut > .zero { param.element("fadeOut", [("type", "linear"), ("duration", t(clip.fadeOut))]) }
                if let animation { param.add(animation) }
            }
        }

        mutating func volume(_ clip: Clip, fader: Double, _ el: XMLOut, localStart: Time, fadeIn: Bool, fadeOut: Bool) {
            let gain = clip.volume * fader
            let ceiling = pow(10.0, 12.0 / 20.0)
            if gain > ceiling || clip.keyframes.volume.contains(where: { $0.value * fader > ceiling }) {
                context.warnings.note("FCPXML limits volume to +12 dB", context.label(clip))
            }
            let animation = keyframes(clip.keyframes.volume, of: clip, localStart: localStart) { Self.decibels($0 * fader) }
            let fades = (fadeIn && clip.fadeIn > .zero) || (fadeOut && clip.fadeOut > .zero)
            guard gain != 1 || animation != nil || fades else { return }
            let adjust = el.element("adjust-volume", [("amount", Self.decibels(gain))])
            if animation != nil || fades {
                let param = adjust.element("param", [("name", "amount")])
                if fadeIn, clip.fadeIn > .zero { param.element("fadeIn", [("type", "easeIn"), ("duration", t(clip.fadeIn))]) }
                if fadeOut, clip.fadeOut > .zero { param.element("fadeOut", [("type", "easeIn"), ("duration", t(clip.fadeOut))]) }
                if let animation { param.add(animation) }
            }
        }

        /// A title's words and their look (`text` and `text-style-def`).
        mutating func titleText(_ title: TitleContent) -> [XMLOut] {
            styles += 1
            let id = "ts\(styles)"
            let words = title.uppercase ? title.text.uppercased() : title.text
            let text = XMLOut("text")
            text.add(XMLOut("text-style", [("ref", id)], text: words))
            let parts = title.fontName.split(separator: "-", maxSplits: 1).map(String.init)
            let family = Self.spacedFamily(parts.first ?? "Helvetica")
            let face = parts.count > 1 ? Self.spacedFamily(parts[1]) : "Regular"
            let c = title.color
            let style = XMLOut("text-style", [("font", family), ("fontSize", Self.number(title.size * 1080)), ("fontFace", face),
                                              ("fontColor", "\(Self.number(c.red)) \(Self.number(c.green)) \(Self.number(c.blue)) \(Self.number(c.alpha))"),
                                              ("alignment", title.alignment == .leading ? "left" : title.alignment == .trailing ? "right" : "center")])
            if let o = title.outline {
                style.set("strokeColor", "\(Self.number(o.red)) \(Self.number(o.green)) \(Self.number(o.blue)) \(Self.number(o.alpha))")
                style.set("strokeWidth", Self.number(title.outlineWidth * title.size * 1080))
            }
            if let s = title.shadow {
                style.set("shadowColor", "\(Self.number(s.red)) \(Self.number(s.green)) \(Self.number(s.blue)) \(Self.number(s.alpha))")
                style.set("shadowBlurRadius", Self.number(title.shadowRadius * title.size * 1080))
            }
            let def = XMLOut("text-style-def", [("id", id)])
            def.add(style)
            return [text, def]
        }

        /// "HelveticaNeue" as Final Cut writes a font family: "Helvetica Neue".
        static func spacedFamily(_ name: String) -> String {
            var out = ""
            var previous: Character?
            for ch in name {
                if ch.isUppercase, let p = previous, p.isLowercase { out.append(" ") }
                out.append(ch)
                previous = ch
            }
            return out
        }
    }
}
