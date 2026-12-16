import Foundation

/// Reads FCPXML (Final Cut Pro 10, LumaFusion and DaVinci Resolve write it; versions 1.8 to 1.13).
///
/// FCPXML nests time: each element's `offset` is a time in its parent's own timeline, and its `start` is where
/// its own timeline begins. A `Mapping` turns a parent's time into project time as the tree is walked. The
/// primary storyline is lane 0; connected clips and storylines sit on lanes above (video) or below (sound) it,
/// which become extra tracks.
enum FCPXMLImporter {
    static func read(_ root: XMLNode, name: String) throws -> ImportBuilder {
        guard root.name == "fcpxml" else { throw ImportError.unreadable("not an FCPXML file") }
        var reader = Reader(root: root)
        return try reader.run(fallbackName: name)
    }

    /// Project time of a time in some element's own timeline.
    struct Mapping {
        var timeline: Time
        var local: Time
        var speed: Double = 1
        func callAsFunction(_ t: Time) -> Time { timeline + (t - local).scaled(by: 1 / speed) }
    }

    struct Context {
        var map: Mapping
        var lane: Int
        /// Inside a compound or multicam clip, only what the clip shows of its contents plays.
        var window: TimeRange?
    }

    /// The clip last added on each lane, for turning a transition next to an empty spot into a fade.
    struct Added { var video: Bool; var key: Int; var index: Int }

    struct Reader {
        let root: XMLNode
        var formats: [String: XMLNode] = [:]
        var assets: [String: XMLNode] = [:]
        var effects: [String: XMLNode] = [:]
        var media: [String: XMLNode] = [:]
        var builder = ImportBuilder(name: "", settings: ProjectSettings())
        /// The compound clips' sequences being read, so one that holds itself isn't read for ever.
        var reading: Set<String> = []
        private var conflictingLayouts: Set<String> = []

        init(root: XMLNode) {
            self.root = root
            for resources in root.children("resources") {
                for r in resources.children {
                    guard let id = r["id"] else { continue }
                    switch r.name {
                    case "format": formats[id] = r
                    case "asset": assets[id] = r
                    case "effect": effects[id] = r
                    case "media": media[id] = r
                    default: break
                    }
                }
            }
        }

        mutating func run(fallbackName: String) throws -> ImportBuilder {
            var projects: [XMLNode] = [], sequences: [XMLNode] = []
            for child in root.children where child.name != "resources" {
                child.all("project", into: &projects)
                child.all("sequence", into: &sequences)
            }
            guard let sequence = sequences.first else { throw ImportError.noSequence }
            if projects.count > 1 {
                builder.warn("The file holds \(projects.count) projects; only the first (\(projects[0]["name"] ?? "unnamed")) was brought in.")
            }
            builder.name = projects.first?["name"] ?? fallbackName
            var settings = ProjectSettings(sizeChosen: true)  // the file's own size, not a default
            if let format = sequence["format"].flatMap({ formats[$0] }) {
                if let rate = Self.frameRate(format["frameDuration"]) { settings.frameRate = rate } else {
                    builder.warn("The timeline's frame rate isn't given; 30 frames per second was used.")
                }
                if let w = format["width"].flatMap(Int.init), let h = format["height"].flatMap(Int.init), w > 0, h > 0 {
                    settings.width = w; settings.height = h
                }
            }
            builder.settings = settings
            let tcStart = ImportTime.rational(sequence["tcStart"]) ?? .zero
            guard let spine = sequence.child("spine") else { throw ImportError.noSequence }
            walkSpine(spine, Context(map: Mapping(timeline: .zero, local: tcStart), lane: 0), lane: 0)
            silenceConflictingLayouts()
            return builder
        }

        /// All edits of one asset share its source table. A later conflicting
        /// layout would reinterpret earlier clips, even in a completed compound.
        private mutating func silenceConflictingLayouts() {
            let keys = conflictingLayouts
            guard !keys.isEmpty else { return }
            func mute(_ tracks: inout [Int: ImportBuilder.TrackDraft]) {
                for (lane, var track) in tracks {
                    for i in track.clips.indices {
                        if let key = track.clips[i].media, keys.contains(key) { track.clips[i].muted = true }
                    }
                    tracks[lane] = track
                }
            }
            mute(&builder.video)
            mute(&builder.audio)
            for i in builder.sequences.indices {
                mute(&builder.sequences[i].video)
                mute(&builder.sequences[i].audio)
            }
            for key in keys {
                builder.updateMedia(key) { media in
                    media.audioStreams = media.audioStreams?.indices.map { MediaAudioStream(index: $0) }
                }
            }
        }

        static func frameRate(_ duration: String?) -> FrameRate? {
            guard var s = duration?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            if s.hasSuffix("s") { s.removeLast() }
            let parts = s.split(separator: "/").compactMap { Int64($0) }
            let (n, d) = parts.count == 2 ? (parts[0], parts[1]) : parts.count == 1 ? (parts[0], 1) : (0, 0)
            guard n > 0, d > 0 else { return nil }
            func gcd(_ a: Int64, _ b: Int64) -> Int64 { b == 0 ? a : gcd(b, a % b) }
            let g = gcd(n, d)
            return ImportTime.sensible(FrameRate(d / g, n / g))
        }

        // MARK: Walking

        /// A storyline: its items follow each other, transitions sit across the cuts between them.
        mutating func walkSpine(_ spine: XMLNode, _ ctx: Context, lane: Int) {
            var cursor: Time?
            var transition: Transition?
            var previousWasClip = false
            var lastAdded: Added?
            for el in spine.children {
                guard Self.timelineItems.contains(el.name) || el.name == "transition" else {
                    builder.warn("\u{201C}\(el.name)\u{201D} items aren't supported and were left out.")
                    continue
                }
                let offset = ImportTime.rational(el["offset"]) ?? cursor ?? .zero
                let duration = ImportTime.rational(el["duration"]) ?? .zero
                if el.name == "transition" {
                    transition = Transition(kind: transitionKind(el), duration: duration.scaled(by: 1 / ctx.map.speed))
                    continue
                }
                var ctxHere = ctx
                ctxHere.lane = lane
                let pending = transition
                let incoming = previousWasClip && el.name != "gap" ? pending : nil
                let added = item(el, offset: offset, ctxHere, transition: incoming)
                if let pending, incoming == nil || added == nil {
                    // A transition from or to an empty spot: a fade from or to black.
                    if let added, !previousWasClip { setFade(added, fadeIn: pending.duration) }
                    else if previousWasClip, let lastAdded { setFade(lastAdded, fadeOut: pending.duration) }
                }
                transition = nil
                previousWasClip = added != nil
                if let added { lastAdded = added }
                cursor = offset + duration
            }
            if let transition, previousWasClip, let lastAdded { setFade(lastAdded, fadeOut: transition.duration) }
        }

        mutating func setFade(_ at: Added, fadeIn: Time? = nil, fadeOut: Time? = nil) {
            if at.video {
                if let fadeIn { builder.video[at.key]?.clips[at.index].fadeIn = fadeIn }
                if let fadeOut { builder.video[at.key]?.clips[at.index].fadeOut = fadeOut }
            } else {
                if let fadeIn { builder.audio[at.key]?.clips[at.index].fadeIn = fadeIn }
                if let fadeOut { builder.audio[at.key]?.clips[at.index].fadeOut = fadeOut }
            }
        }

        static let timelineItems: Set<String> = ["asset-clip", "clip", "video", "audio", "gap", "title", "ref-clip",
                                                  "sync-clip", "mc-clip", "audition", "spine"]

        /// One element of a storyline at `offset` in its parent's time. Gives where its main clip went, if any.
        @discardableResult
        mutating func item(_ el: XMLNode, offset: Time, _ ctx: Context, transition: Transition?) -> Added? {
            let label = "\u{201C}\(el["name"] ?? el.name)\u{201D}"
            let start = ctx.map(offset)
            let duration = (ImportTime.rational(el["duration"]) ?? .zero).scaled(by: 1 / ctx.map.speed)
            if el["enabled"] == "0" {
                builder.warn("The disabled clip \(label) was left out.")
                // Connected lanes can still be live when just the picture is
                // disabled. Keep their time anchor, without restoring its sound.
                guard el.name == "asset-clip" || el.name == "ref-clip" else { return nil }
            }
            var added: Added?
            switch el["enabled"] == "0" ? "gap" : el.name {
            case "gap":
                break
            case "asset-clip":
                added = assetClip(el, start: start, duration: duration, ctx, transition: transition, label: label)
            case "clip", "video", "audio":
                added = plainClip(el, start: start, duration: duration, ctx, transition: transition, label: label)
            case "title":
                added = title(el, start: start, duration: duration, ctx, transition: transition)
            case "ref-clip":
                added = compoundClip(el, start: start, duration: duration, ctx, transition: transition, label: label)
            case "sync-clip", "mc-clip":
                added = container(el, start: start, duration: duration, ctx, transition: transition, label: label)
            case "audition":
                // The first clip of an audition is the one in use.
                if let pick = el.children.first(where: { Self.timelineItems.contains($0.name) }) {
                    added = item(pick, offset: offset, ctx, transition: transition)
                }
                return added
            case "spine":
                // A storyline of its own, connected to its parent.
                let first = el.children.first { Self.timelineItems.contains($0.name) }
                let local = ImportTime.rational(first?["offset"]) ?? .zero
                let lane = ctx.lane + Self.lane(el)
                walkSpine(el, Context(map: Mapping(timeline: start, local: local, speed: ctx.map.speed),
                                      lane: lane, window: ctx.window), lane: lane)
                return nil
            default:
                return nil
            }
            // Connected clips, storylines and markers hang off this element, in its own time.
            let localStart = ImportTime.rational(el["start"]) ?? defaultStart(el)
            let inner = Mapping(timeline: start, local: localStart)
            for child in el.children {
                if Self.timelineItems.contains(child.name), child["lane"] != nil {
                    let lane = Self.lane(child)
                    var c = Context(map: inner, lane: ctx.lane + lane, window: ctx.window)
                    if child.name == "spine" { c.lane = ctx.lane; item(child, offset: ImportTime.rational(child["offset"]) ?? .zero, c, transition: nil); continue }
                    item(child, offset: ImportTime.rational(child["offset"]) ?? .zero, c, transition: nil)
                } else if child.name == "marker" || child.name == "chapter-marker" {
                    guard let at = ImportTime.rational(child["start"]) else { continue }
                    let time = inner(at)
                    guard time >= start, time < start + max(duration, Time(flicks: 1)) else { continue }
                    let color: MarkerColor = child.name == "chapter-marker" ? .orange
                        : child["completed"] == "0" ? .red : child["completed"] == "1" ? .green : .blue
                    builder.markers.append(Marker(time: time, name: child["value"] ?? "", color: color))
                }
            }
            return added
        }

        /// A connected item's lane, kept to a sensible number of tracks.
        static func lane(_ el: XMLNode) -> Int { max(-99, min(99, Int(el["lane"] ?? "") ?? 0)) }

        func defaultStart(_ el: XMLNode) -> Time {
            if el.name == "asset-clip", let asset = el["ref"].flatMap({ assets[$0] }) {
                return ImportTime.rational(asset["start"]) ?? .zero
            }
            return .zero
        }

        // MARK: Clips

        /// The media for an asset, added once.
        mutating func assetMedia(_ id: String) -> (key: String, video: Bool, audio: Bool, start: Time, image: Bool)? {
            guard let asset = assets[id] else { return nil }
            let key = "asset:" + id
            let rep = asset.children("media-rep").first { $0["kind"] == "original-media" } ?? asset.child("media-rep")
            let path = rep?["src"] ?? asset["src"] ?? ""
            let duration = ImportTime.rational(asset["duration"])
            let hasVideo = asset["hasVideo"] == "1", hasAudio = asset["hasAudio"] == "1"
            let fileName = ImportedMedia.fileName(in: path) ?? ""
            let image = ImportBuilder.looksLikeImage(fileName) || (hasVideo && (duration ?? .zero) == .zero)
            if !builder.hasMedia(key) {
                var d = ImportBuilder.MediaDraft(key: key, name: asset["name"] ?? fileName, path: path)
                d.kind = image ? .image : hasVideo ? .video : hasAudio ? .audio : nil
                d.duration = image ? nil : duration.flatMap { $0 > .zero ? $0 : nil }
                d.hasAudio = hasAudio
                if hasAudio, let count = asset["audioSources"].flatMap(Int.init), (2...256).contains(count) {
                    d.audioStreams = (0..<count).map { MediaAudioStream(index: $0) }
                } else if hasAudio, asset["audioChannels"] == "1" {
                    d.audioStreams = [MediaAudioStream(index: 0, channels: 1)]
                }
                if let format = asset["format"].flatMap({ formats[$0] }) {
                    d.width = format["width"].flatMap(Int.init) ?? 0
                    d.height = format["height"].flatMap(Int.init) ?? 0
                    if !image { d.frameRate = Self.frameRate(format["frameDuration"]) }
                }
                builder.addMedia(d)
            }
            return (key, hasVideo || image || (!hasAudio), hasAudio, ImportTime.rational(asset["start"]) ?? .zero, image)
        }

        mutating func assetClip(_ el: XMLNode, start: Time, duration: Time, _ ctx: Context, transition: Transition?,
                                label: String) -> Added? {
            guard let ref = el["ref"], let a = assetMedia(ref) else {
                builder.warn("The clip \(label) points at media the file doesn't describe; it was left out.")
                return nil
            }
            let localStart = ImportTime.rational(el["start"]) ?? a.start
            let enable = el["srcEnable"] ?? "all"
            let retime = timing(el, localStart: localStart, duration: duration, label: label)
            var raw = ImportBuilder.RawClip(media: a.key, name: label, start: start, duration: duration,
                                            sourceStart: retime.source - a.start, speed: retime.speed)
            raw.transitionIn = transition
            raw.reversed = retime.reversed
            adjustments(el, into: &raw, label: label, localStart: localStart)
            let asVideo = a.video && enable != "audio"
            if enable == "video" || (asVideo && !a.audio) { raw.muted = true }
            if a.audio, enable != "video" {
                routeAudio(el, key: a.key, asset: assets[ref], raw: &raw, label: label)
            }
            return addTimed(raw, video: asVideo, element: el, localStart: localStart, context: ctx)
        }

        /// A component's gain is safe on the whole clip only when every active
        /// component has the same constant gain. Never drop a timed mute.
        static func commonGain(_ components: [XMLNode]) -> Double? {
            var common: Double?
            for component in components {
                guard component.child("mute") == nil else { return nil }
                var gain = 1.0
                if let volume = component.child("adjust-volume") {
                    guard volume.children.isEmpty, let db = decibels(volume["amount"]) else { return nil }
                    gain = pow(10, db / 20)
                    guard gain.isFinite else { return nil }
                }
                if let common, common != gain { return nil }
                common = gain
            }
            return common ?? 1
        }

        /// One component per source, described by consecutive, 1-based
        /// channel numbers. A stereo pair is one source, not two microphones.
        mutating func routeAudio(_ element: XMLNode, key: String, asset: XMLNode?,
                                 raw: inout ImportBuilder.RawClip, label: String, audio: XMLNode? = nil) {
            var components = element.children("audio-channel-source")
            let declared = asset?["audioSources"].flatMap(Int.init) ?? 1
            let total = asset?["audioChannels"].flatMap(Int.init)
            var active = components.filter { $0["enabled"] != "0" && $0["active"] != "0" }
            if !components.isEmpty && active.isEmpty {
                raw.muted = true
                return
            }
            if !(1...256).contains(declared) ||
                (asset?["audioSources"] != nil && asset?["audioSources"].flatMap(Int.init) == nil) ||
                (asset?["audioChannels"] != nil && (total ?? 0) < declared) {
                raw.muted = true
                builder.warn("The audio source counts on \(label) are invalid. Its audio was muted.")
                return
            }
            guard let gain = Self.commonGain(active), (gain * raw.volume).isFinite,
                  gain == 1 || raw.keyframes.volume.isEmpty else {
                raw.muted = true
                builder.warn("The separate channel mutes or levels on \(label) can’t be represented. Its audio was muted.")
                return
            }
            raw.volume *= gain

            // A bare audio piece can carry its own channel selector. Its
            // adjust-volume has already been read, unlike a component's.
            if let audio {
                if components.isEmpty, audio["srcCh"] != nil {
                    components = [audio]
                    active = components
                } else if let channels = audio["srcCh"],
                          channels != active.compactMap({ $0["srcCh"] }).joined(separator: ",") {
                    raw.muted = true
                    builder.warn("The channel selections on \(label) disagree. Its audio was muted.")
                    return
                }
                if let id = audio["srcID"] {
                    // Track identifiers alone need not be consecutive channel
                    // numbers. Accept only an independently verifiable match.
                    let selected = active.first?["srcCh"] ?? audio["srcCh"]
                    guard (declared == 1 && id == "1") ||
                            (declared == total && active.count <= 1 && selected == id) else {
                        raw.muted = true
                        builder.warn("The source track on \(label) is unclear. Its audio was muted.")
                        return
                    }
                }
            }
            guard declared > 1 else {
                if active.count < components.count || (!components.isEmpty && (total == nil ||
                    Self.sourceWidths(components, declared: components.count, total: total) == nil)) {
                    raw.muted = true
                    builder.warn("Individual channels of a single source on \(label) can’t be selected. Its audio was muted.")
                }
                return
            }
            if components.isEmpty, builder.media(for: key)?.audioStreams != nil {
                // An audio piece represents one source. Only a whole asset
                // without any channel selection can play the default mix.
                if audio != nil {
                    raw.muted = true
                    builder.warn("The source track on \(label) is unclear. Its audio was muted.")
                    return
                }
                raw.audioStream = Clip.allAudioStreams
                return
            }
            // A file of mono sources also has an unambiguous mapping when
            // Final Cut lists just the one selected channel.
            if declared == total, (2...256).contains(declared), components.count == 1,
               let channel = components[0]["srcCh"].flatMap(Int.init), (1...declared).contains(channel) {
                raw.audioStream = channel == 1 ? nil : channel - 1
                builder.updateMedia(key) { media in
                    media.audioStreams = (0..<declared).map { MediaAudioStream(index: $0, channels: 1) }
                }
                return
            }
            guard (total != nil || active.count == declared),
                  let widths = Self.sourceWidths(components, declared: declared, total: total),
                  active.count == 1 || active.count == declared else {
                raw.muted = true
                builder.warn("The microphone layout for \(label) can’t be represented. Its audio was muted.")
                return
            }
            if let prior = builder.media(for: key)?.audioStreams?.map(\.channels),
               !prior.contains(0), prior != widths {
                conflictingLayouts.insert(key)
                builder.warn("The microphone layouts on \(label) are conflicting. All uses of this recording were muted.")
                raw.muted = true
                return
            }
            builder.updateMedia(key) { media in
                media.audioStreams = widths.enumerated().map { MediaAudioStream(index: $0.offset, channels: $0.element) }
            }
            if active.count == declared {
                raw.audioStream = Clip.allAudioStreams
            } else if let selected = components.firstIndex(where: { $0["enabled"] != "0" && $0["active"] != "0" }) {
                raw.audioStream = selected == 0 ? nil : selected
            }
        }

        static func sourceWidths(_ components: [XMLNode], declared: Int, total: Int?) -> [Int]? {
            guard declared <= 256, components.count == declared else { return nil }
            var next = 1, widths: [Int] = []
            for component in components {
                guard let list = component["srcCh"] else { return nil }
                let channels = list.split(separator: ",", omittingEmptySubsequences: false)
                guard (1...64).contains(channels.count) else { return nil }
                for channel in channels {
                    guard Int(channel.trimmingCharacters(in: .whitespaces)) == next else { return nil }
                    next += 1
                }
                widths.append(channels.count)
            }
            if let total, next - 1 != total { return nil }
            return widths
        }

        /// A clip holding video and audio pieces, or a bare video or audio element.
        mutating func plainClip(_ el: XMLNode, start: Time, duration: Time, _ ctx: Context, transition: Transition?,
                                label: String) -> Added? {
            let piece = el.name == "clip" ? (el.child("video") ?? el.child("audio")) : el
            guard let piece, let ref = piece["ref"] else {
                builder.warn("The clip \(label) holds nothing that could be brought in; it was left out.")
                return nil
            }
            guard let a = assetMedia(ref) else {
                if effects[ref] != nil {
                    builder.warn("The generator \(label) (a built-in background or shape) isn't supported and was left out.")
                } else {
                    builder.warn("The clip \(label) points at media the file doesn't describe; it was left out.")
                }
                return nil
            }
            let localStart = ImportTime.rational(el["start"]) ?? (el.name == "clip" ? .zero : a.start)
            let retime = timing(el, localStart: localStart, duration: duration, label: label)
            var source = retime.source
            if el.name == "clip" {
                // The piece's own `offset` is where it sits in the clip's time; its `start` where it starts in the file.
                let pieceOffset = ImportTime.rational(piece["offset"]) ?? .zero
                let pieceStart = ImportTime.rational(piece["start"]) ?? ImportTime.rational(piece["offset"]) ?? a.start
                source = pieceStart + (retime.source - pieceOffset)
            }
            var raw = ImportBuilder.RawClip(media: a.key, name: label, start: start, duration: duration,
                                            sourceStart: source - a.start, speed: retime.speed)
            raw.transitionIn = transition
            raw.reversed = retime.reversed
            let pieces = el.name == "audio" ? [el] : el.children("audio").filter { $0["lane"] == nil }
            let origin = el.name == "clip" ? pieces.first.flatMap { Self.audioOrigin(of: $0, assetStart: a.start) } : nil
            adjustments(el, into: &raw, label: label, localStart: localStart, audioOrigin: origin)
            if el.name == "clip" {
                for p in el.children where (p.name == "video" || p.name == "audio") && p["lane"] == nil {
                    // The audio element's own keys use recording timecode, unlike its parent's.
                    adjustments(p, into: &raw, label: label, localStart: localStart,
                                audioOrigin: p.name == "audio" ? a.start : nil)
                }
            }
            let isVideo = (el.name == "video" || (el.name == "clip" && el.child("video") != nil)) && a.video
            if isVideo && (!a.audio || el.name == "video" || el["srcEnable"] == "video" || pieces.isEmpty) {
                raw.muted = true
            } else if pieces.count > 1 || pieces.first.map({ $0["ref"] != ref }) == true {
                raw.muted = true
                builder.warn("The separate sound pieces on \(label) can’t be represented. Its audio was muted.")
            } else if pieces.first?["enabled"] == "0" {
                raw.muted = true
            } else {
                routeAudio(el, key: a.key, asset: assets[ref], raw: &raw, label: label, audio: pieces.first)
            }
            return addTimed(raw, video: isVideo, element: el, localStart: localStart, context: ctx,
                            audioPiece: el.name == "clip" ? pieces.first : nil, assetStart: a.start)
        }

        mutating func add(_ raw: ImportBuilder.RawClip, video: Bool, _ ctx: Context) -> Added? {
            var raw = raw
            if let window = ctx.window {
                // Only the part a compound clip shows.
                let end = min(raw.start + raw.duration, window.end)
                if raw.start < window.start {
                    raw.sourceStart += (window.start - raw.start).scaled(by: raw.speed)
                    raw.start = window.start
                    raw.transitionIn = nil
                }
                raw.duration = end - raw.start
                guard raw.duration > .zero else { return nil }
            }
            if video {
                builder.add(raw, video: ctx.lane)
                return Added(video: true, key: ctx.lane, index: builder.video[ctx.lane]!.clips.count - 1)
            }
            // Sound: the primary storyline's on A1, then each lane below it; lanes above after those.
            let key = ctx.lane <= 0 ? -ctx.lane : 100 + ctx.lane
            builder.add(raw, audio: key)
            return Added(video: false, key: key, index: builder.audio[key]!.clips.count - 1)
        }

        /// Where in its file a clip starts and how fast it plays, from its `timeMap` (speed changes) if it has one.
        /// Where a clip starts in its file, its speed, and whether it plays backwards (a time map going down).
        mutating func timing(_ el: XMLNode, localStart: Time, duration: Time, label: String) -> (source: Time, speed: Double, reversed: Bool) {
            guard let map = el.child("timeMap") else { return (localStart, 1, false) }
            let points = map.children("timept").compactMap { p -> (Time, Time)? in
                guard let t = ImportTime.rational(p["time"]), let v = ImportTime.rational(p["value"]) else { return nil }
                return (t, v)
            }.sorted { $0.0 < $1.0 }
            guard points.count >= 2 else { return (points.first?.1 ?? localStart, 1, false) }
            func value(_ t: Time) -> Time {
                var i = 0
                while i < points.count - 2, points[i + 1].0 <= t { i += 1 }
                let (t0, v0) = points[i], (t1, v1) = points[i + 1]
                guard t1 > t0 else { return v0 }
                let step = Double((t - t0).flicks) * Double((v1 - v0).flicks) / Double((t1 - t0).flicks)
                guard step.isFinite, abs(step) < ImportTime.limit * Double(Time.perSecond) else { return v0 }
                return v0 + Time(flicks: Int64(step.rounded()))
            }
            let a = value(localStart), b = value(localStart + duration)
            let speed = duration > .zero ? Double((b - a).flicks) / Double(duration.flicks) : 1
            var slopes = Set<Int64>()
            for (p, q) in zip(points, points.dropFirst()) where q.0 > p.0 && q.0 > localStart && p.0 < localStart + duration {
                let slope = Double((q.1 - p.1).flicks) / Double((q.0 - p.0).flicks)
                if slope.isFinite, abs(slope) < 1e6 { slopes.insert(Int64((slope * 1000).rounded())) }
            }
            if slopes.count > 1 { builder.warn("The speed ramp on \(label) was brought in as one steady speed.") }
            return (speed < 0 ? b : a, ImportTime.speed(speed), speed < 0)
        }

        /// Volume, opacity and position, where simple; anything else is named in a warning. `localStart` is the
        /// clip's own time at its start, which keyframe times count from.
        mutating func adjustments(_ el: XMLNode, into raw: inout ImportBuilder.RawClip, label: String,
                                  localStart: Time = .zero, audioOrigin: Time? = nil) {
            for adj in el.children {
                switch adj.name {
                case "adjust-volume":
                    let parentGain = raw.volume
                    let gain = Self.decibels(adj["amount"]).map { pow(10, $0 / 20) } ?? 1
                    raw.volume *= gain
                    // A J cut can start earlier than the picture. Retain the
                    // signed delta until after mapping the key to its file.
                    let list = animation(adj, sourceTime: { time in
                        if let audioOrigin { return max(.zero, time - audioOrigin) }
                        return max(.zero, raw.sourceStart + (time - localStart).scaled(by: raw.speed))
                    }) { Self.decibels($0).map { pow(10, $0 / 20) } }
                    guard let list else {
                        builder.warn("Volume changes over time on \(label) weren't brought in.")
                        continue
                    }
                    // A wrapped piece and its parent both affect the sound. A
                    // static level scales the other's envelope, even at unity.
                    guard list.isEmpty || raw.keyframes.volume.isEmpty else {
                        raw.muted = true
                        builder.warn("Two volume animations on \(label) can’t be combined. Its audio was muted.")
                        continue
                    }
                    let scale = list.isEmpty ? gain : parentGain
                    if !list.isEmpty { raw.keyframes.volume = list }
                    if scale != 1 {
                        for i in raw.keyframes.volume.indices { raw.keyframes.volume[i].value *= scale }
                    }
                case "adjust-blend":
                    if let a = adj["amount"].flatMap(Double.init) { raw.opacity = a }
                    if adj["mode"] != nil && adj["mode"] != "0" { builder.warn("The blend mode on \(label) wasn't brought in.") }
                    let list = animation(adj, sourceTime: { time in
                        raw.sourceStart + max(.zero, time - localStart).scaled(by: raw.speed)
                    }) { Double($0) }
                    if let list { raw.keyframes.opacity = list } else { builder.warn("Opacity changes over time on \(label) weren't brought in.") }
                case "adjust-transform":
                    // FCPXML positions are in hundredths of the frame's height, y up; turns are anticlockwise.
                    let w = Double(max(builder.settings.width, 1)), h = Double(max(builder.settings.height, 1))
                    let pos = (adj["position"] ?? "0 0").split(separator: " ").compactMap { Double($0) }
                    if pos.count == 2 { raw.transform.x = pos[0] / 100 * h / w; raw.transform.y = -pos[1] / 100 }
                    let scale = (adj["scale"] ?? "1 1").split(separator: " ").compactMap { Double($0) }
                    if scale.count == 2 {
                        raw.transform.scale = (scale[0] + scale[1]) / 2
                        if abs(scale[0] - scale[1]) > 0.001 { builder.warn("\(label) is stretched unevenly in the original; it keeps its shape here.") }
                    }
                    if let r = adj["rotation"].flatMap(Double.init) { raw.transform.rotation = -r }
                    if adj.child("param") != nil { builder.warn("Movement over time on \(label) wasn't brought in.") }
                case "adjust-crop", "adjust-corners", "adjust-stabilization", "adjust-rollingShutter", "adjust-360-transform",
                     "adjust-colorConform", "adjust-reorient", "adjust-orientation", "adjust-cinematic", "adjust-panner",
                     "adjust-EQ", "adjust-matchEQ", "adjust-noiseReduction", "adjust-humReduction", "adjust-loudness",
                     "adjust-voiceIsolation":
                    let what = adj.name.dropFirst("adjust-".count)
                    builder.warn("The \(what) setting on \(label) wasn't brought in.")
                case "filter-video", "filter-audio":
                    builder.warn("The effect \u{201C}\(adj["name"] ?? "effect")\u{201D} on \(label) wasn't brought in.")
                default: break
                }
            }
        }

        /// The keyframes of an adjustment's `amount`, at the clip's source times, straight lines between them: [] when
        /// it has none, nil when it changes over time in a way that can't be read (other parameters, or a keyframe
        /// that isn't a number). Fades are read with the transitions.
        func animation(_ adj: XMLNode, sourceTime: (Time) -> Time, value: (String) -> Double?) -> [Keyframe]? {
            var out: [Keyframe] = []
            for param in adj.children("param") {
                guard param["name"] == "amount" else { return nil }
                for child in param.children where child.name != "fadeIn" && child.name != "fadeOut" {
                    guard child.name == "keyframeAnimation" else { return nil }
                    for k in child.children("keyframe") {
                        guard let time = ImportTime.rational(k["time"]), let v = k["value"].flatMap(value), v.isFinite else { return nil }
                        out.append(Keyframe(time: sourceTime(time), value: v))
                    }
                }
            }
            out.sort { $0.time < $1.time }
            var unique: [Keyframe] = []
            for k in out { if unique.last?.time == k.time { unique[unique.count - 1] = k } else { unique.append(k) } }
            return unique.count > 1 ? unique : []
        }

        static func decibels(_ text: String?) -> Double? {
            guard var s = text?.trimmingCharacters(in: .whitespaces) else { return nil }
            if s.lowercased().hasSuffix("db") { s.removeLast(2) }
            return Double(s)
        }

        // MARK: Titles, transitions, compound clips

        mutating func title(_ el: XMLNode, start: Time, duration: Time, _ ctx: Context, transition: Transition?) -> Added? {
            var styles: [String: XMLNode] = [:]
            var all: [XMLNode] = []
            el.all("text-style-def", into: &all)
            for def in all { if let id = def["id"], let style = def.child("text-style") { styles[id] = style } }
            var lines: [String] = []
            var used: XMLNode?
            for text in el.children("text") {
                var line = ""
                for piece in text.children("text-style") {
                    line += piece.text
                    if used == nil { used = piece["ref"].flatMap { styles[$0] } }
                }
                if hasBareWords(text) { line += text.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                lines.append(line)
            }
            var content = TitleContent(text: lines.joined(separator: "\n"))
            if content.text.isEmpty { content.text = el["name"] ?? "Title" }
            if let style = used ?? styles.values.first {
                if let font = style["font"] {
                    let face = (style["fontFace"] ?? (style["bold"] == "1" ? "Bold" : "Regular")).replacingOccurrences(of: " ", with: "")
                    content.fontName = font.replacingOccurrences(of: " ", with: "") + (face == "Regular" ? "" : "-" + face)
                }
                // Final Cut's title sizes are points on a 1080-high frame.
                if let size = style["fontSize"].flatMap(Double.init) { content.size = size / 1080 }
                if let c = Self.color(style["fontColor"]) { content.color = c }
                switch style["alignment"] {
                case "left": content.alignment = .leading
                case "right": content.alignment = .trailing
                default: content.alignment = .center
                }
            }
            if !el.children("param").isEmpty {
                builder.warn("Titles keep their words, font, size, colour and alignment; their position and animation weren't brought in.")
            }
            var raw = ImportBuilder.RawClip(media: nil, title: content, name: "the title \u{201C}\(content.text.prefix(30))\u{201D}",
                                            start: start, duration: duration)
            raw.transitionIn = transition
            adjustments(el, into: &raw, label: raw.name, localStart: ImportTime.rational(el["start"]) ?? .zero)
            return add(raw, video: true, ctx)
        }

        /// Whether a `text` element holds bare words outside any `text-style`.
        private func hasBareWords(_ text: XMLNode) -> Bool { text.children.isEmpty }

        static func color(_ text: String?) -> RGBA? {
            let v = (text ?? "").split(separator: " ").compactMap { Double($0) }
            guard v.count >= 3 else { return nil }
            return RGBA(v[0], v[1], v[2], v.count > 3 ? v[3] : 1)
        }

        mutating func transitionKind(_ el: XMLNode) -> TransitionKind {
            let name = (el["name"] ?? el.child("filter-video")?["name"] ?? el.child("filter-video")?["ref"].flatMap { effects[$0]?["name"] } ?? "").lowercased()
            return Self.transitionKind(named: name) { builder.warn($0) }
        }

        static func transitionKind(named raw: String, warn: (String) -> Void) -> TransitionKind {
            let name = raw.lowercased()
            if name.contains("black") { return .dipToBlack }
            if name.contains("white") || name.contains("flash") { return .dipToWhite }
            if name.contains("wipe") || name.contains("slide") || name.contains("push") {
                warn("Wipes and slides were brought in as a left wipe.")
                return .wipeLeft
            }
            if name.isEmpty || name.contains("dissolve") || name.contains("cross") || name.contains("fade") { return .crossDissolve }
            warn("The transition \u{201C}\(raw)\u{201D} was brought in as a cross dissolve.")
            return .crossDissolve
        }

        /// A compound clip: its sequence read once into a nested sequence of its own, and a clip of it here.
        mutating func compoundClip(_ el: XMLNode, start: Time, duration: Time, _ ctx: Context, transition: Transition?,
                                   label: String) -> Added? {
            guard let ref = el["ref"], let resource = media[ref], let seq = resource.child("sequence"),
                  let spine = seq.child("spine") else {
                builder.warn("The compound clip \(label) is missing its contents; it was left out.")
                return nil
            }
            let key = "sequence:" + ref
            // A compound clip's own timeline starts at its sequence's start timecode.
            let tc = ImportTime.rational(seq["tcStart"]) ?? .zero
            if !builder.hasMedia(key) {
                guard !reading.contains(key) else {
                    builder.warn("The compound clip \(label) holds itself; it was left out.")
                    return nil
                }
                reading.insert(key)
                let (outerVideo, outerAudio, outerMarkers) = (builder.video, builder.audio, builder.markers)
                builder.video = [:]
                builder.audio = [:]
                walkSpine(spine, Context(map: Mapping(timeline: .zero, local: tc), lane: 0), lane: 0)
                let name = resource["name"].flatMap { $0.isEmpty ? nil : $0 } ?? "Compound clip"
                let hasVideo = builder.video.values.contains { !$0.clips.isEmpty }
                let hasAudio = builder.audio.values.contains { !$0.clips.isEmpty }
                    || builder.video.values.contains { $0.clips.contains { c in !c.muted && c.media.flatMap { builder.media(for: $0)?.hasAudio } == true } }
                builder.sequences.append(ImportBuilder.SequenceDraft(key: key, name: name, video: builder.video, audio: builder.audio))
                (builder.video, builder.audio, builder.markers) = (outerVideo, outerAudio, outerMarkers)
                reading.remove(key)
                var d = ImportBuilder.MediaDraft(key: key, name: name)
                d.kind = .sequence
                d.duration = ImportTime.rational(seq["duration"])
                d.width = builder.settings.width
                d.height = builder.settings.height
                d.frameRate = builder.settings.frameRate
                d.hasAudio = hasAudio
                d.hasVideo = hasVideo
                builder.addMedia(d)
            }
            let draft = builder.media(for: key)
            let hasVideo = draft?.hasVideo ?? true, hasAudio = draft?.hasAudio ?? false
            let localStart = ImportTime.rational(el["start"]) ?? tc
            let enable = el["srcEnable"] ?? "all"
            let retime = timing(el, localStart: localStart, duration: duration, label: label)
            var raw = ImportBuilder.RawClip(media: key, name: label, start: start, duration: duration,
                                            sourceStart: retime.source - tc, speed: retime.speed)
            raw.transitionIn = transition
            raw.reversed = retime.reversed
            adjustments(el, into: &raw, label: label, localStart: localStart)
            let asVideo = hasVideo && enable != "audio"
            if enable == "video" || (asVideo && !hasAudio) { raw.muted = true }
            if let role = el.children("audio-role-source").first(where: {
                $0["enabled"] == "0" || $0["active"] == "0" || !$0.children.isEmpty || $0["duration"] != nil || $0["start"] != nil
            }) {
                raw.muted = true
                builder.warn("The individual audio role \(role["role"] ?? "") on \(label) can’t be represented. Its audio was muted.")
            }
            return addTimed(raw, video: asVideo, element: el, localStart: localStart, context: ctx)
        }

        /// Synchronised and multicam clips: their contents are laid out on the timeline in their place.
        mutating func container(_ el: XMLNode, start: Time, duration: Time, _ ctx: Context, transition: Transition?,
                                label: String) -> Added? {
            let localStart = ImportTime.rational(el["start"]) ?? .zero
            if el.child("timeMap") != nil { builder.warn("The speed change on \(label) wasn't brought in.") }
            let window = TimeRange(start: start, duration: duration).clipped(to: ctx.window)
            var inner = Context(map: Mapping(timeline: start, local: localStart), lane: ctx.lane, window: window)
            switch el.name {
            case "sync-clip":
                if let spine = el.child("spine") {
                    let first = spine.children.first { Self.timelineItems.contains($0.name) }
                    let offset = ImportTime.rational(spine["offset"]) ?? ImportTime.rational(first?["offset"]) ?? localStart
                    inner.map = Mapping(timeline: inner.map(offset), local: ImportTime.rational(first?["offset"]) ?? offset)
                    walkSpine(spine, inner, lane: ctx.lane)
                }
            default: // mc-clip
                guard let multicam = el["ref"].flatMap({ media[$0] })?.child("multicam") else {
                    builder.warn("The multicam clip \(label) is missing its angles; it was left out.")
                    return nil
                }
                let sources = el.children("mc-source")
                let videoAngle = sources.first { $0["srcEnable"] == "video" || $0["srcEnable"] == "all" }?["angleID"]
                let audioAngle = sources.first { $0["srcEnable"] == "audio" || $0["srcEnable"] == "all" }?["angleID"]
                guard let angleID = videoAngle ?? audioAngle,
                      let angle = multicam.children("mc-angle").first(where: { $0["angleID"] == angleID }) else {
                    builder.warn("The multicam clip \(label) has no angle chosen; it was left out.")
                    return nil
                }
                inner.map.local = localStart
                if ImportTime.rational(el["start"]) == nil { inner.map.local = ImportTime.rational(multicam["tcStart"]) ?? .zero }
                walkSpine(angle, inner, lane: ctx.lane)
                if audioAngle != nil, audioAngle != angleID {
                    builder.warn("The multicam clip \(label) uses the sound of another angle; the shown angle's own sound was used.")
                }
                builder.warn("Multicam clips were brought in as the angle in use.")
            }
            if transition != nil { builder.warn("A transition into \(label) wasn't brought in.") }
            return nil
        }
    }
}

extension TimeRange {
    func clipped(to other: TimeRange?) -> TimeRange {
        guard let other else { return self }
        let s = max(start, other.start), e = min(end, other.end)
        return TimeRange(start: s, end: max(s, e))
    }
}
