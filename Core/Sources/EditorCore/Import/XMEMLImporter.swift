import Foundation

/// Reads Final Cut Pro 7 XML (`xmeml`), which Premiere Pro and DaVinci Resolve write. Times are whole frames at a
/// `timebase`, with `ntsc` meaning the rate is really timebase × 1000/1001. Picture and sound are separate clips on
/// video and audio tracks.
enum XMEMLImporter {
    static func read(_ root: XMLNode, name: String) throws -> ImportBuilder {
        guard root.name == "xmeml" else { throw ImportError.unreadable("not a Final Cut Pro 7 XML file") }
        var sequences: [XMLNode] = []
        topSequences(root, into: &sequences)
        guard let sequence = sequences.first(where: { $0.child("media") != nil }) else { throw ImportError.noSequence }
        var reader = Reader(root: root, sequence: sequence, fallbackName: name)
        if sequences.count > 1 {
            reader.builder.warn("The file holds \(sequences.count) sequences; only \u{201C}\(reader.builder.name)\u{201D} was brought in.")
        }
        reader.run()
        return reader.builder
    }

    /// Sequences that aren't nested inside a clip.
    private static func topSequences(_ node: XMLNode, into out: inout [XMLNode]) {
        for child in node.children {
            if child.name == "sequence" { out.append(child) } else if child.name != "clipitem" { topSequences(child, into: &out) }
        }
    }

    static func rate(_ node: XMLNode?) -> FrameRate? {
        guard let r = node?.child("rate"), let tb = ImportTime.integer(r.value("timebase")), (1...1000).contains(tb) else { return nil }
        return r.value("ntsc")?.uppercased() == "TRUE" ? FrameRate(tb * 1000, 1001) : FrameRate(tb)
    }

    static func int(_ node: XMLNode?, _ name: String) -> Int64? {
        ImportTime.integer(node?.value(name))
    }

    struct Reader {
        let sequence: XMLNode
        var builder: ImportBuilder
        let rate: FrameRate
        var files: [String: XMLNode] = [:]
        /// Every sequence described in full, by id (a nested one is described once, then referred to by its id).
        var sequencesByID: [String: XMLNode] = [:]
        /// The nested sequences being read, so one that holds itself isn't read for ever.
        var reading: Set<String> = []
        var anonymous = 0

        init(root: XMLNode, sequence: XMLNode, fallbackName: String) {
            self.sequence = sequence
            var settings = ProjectSettings(sizeChosen: true)  // the file's own size, not a default
            rate = XMEMLImporter.rate(sequence) ?? .fps30
            settings.frameRate = rate
            let chars = sequence.path(["media", "video", "format", "samplecharacteristics"])
            if let w = XMEMLImporter.int(chars, "width"), let h = XMEMLImporter.int(chars, "height"), w > 0, h > 0 {
                settings.width = Int(w); settings.height = Int(h)
            }
            let title = sequence.value("name") ?? ""
            builder = ImportBuilder(name: title.isEmpty ? fallbackName : title, settings: settings)
            builder.videoClipsSilent = true
            if XMEMLImporter.rate(sequence) == nil { builder.warn("The sequence's frame rate isn't given; 30 frames per second was used.") }
            // A file is described in full once and then referred to by its id.
            var all: [XMLNode] = []
            root.all("file", into: &all)
            for file in all { if let id = file["id"], !file.children.isEmpty, files[id] == nil { files[id] = file } }
            var sequences: [XMLNode] = []
            root.all("sequence", into: &sequences)
            for s in sequences { if let id = s["id"], s.child("media") != nil, sequencesByID[id] == nil { sequencesByID[id] = s } }
        }

        mutating func run() {
            let media = sequence.child("media")
            for (i, track) in (media?.child("video")?.children("track") ?? []).enumerated() { readTrack(track, video: true, key: i) }
            readAudio(media)
            for marker in sequence.children("marker") {
                guard let at = XMEMLImporter.int(marker, "in"), at >= 0 else { continue }
                let name = [marker.value("name"), marker.value("comment")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
                builder.markers.append(Marker(time: ImportTime.frames(at, rate), name: name))
            }
        }

        struct Cut { var start: Int64; var end: Int64; var cut: Int64; var kind: TransitionKind; var alignment: String }

        enum AudioRoute { case source(Int), mute, duplicate }

        /// A Premiere stereo group uses channel numbers, not file track
        /// numbers. Channels 1+2 of a stereo recording must never select an
        /// independent microphone on the second file track.
        mutating func readAudio(_ media: XMLNode?) {
            let tracks = media?.child("audio")?.children("track") ?? []
            // Group numbers are local to one set of linked clips, not unique
            // within a sequence. Never combine surviving halves of two pairs.
            struct Group: Hashable {
                let number: Int
                let members: [String]
            }
            var groups: [String: Group] = [:]
            var conflicts = Set<String>()
            var filesUsed: [String: [(piece: XMLNode, enabled: Bool)]] = [:]
            // A group may be declared by a linked picture instead of by the
            // channel strips. IDs are local to this sequence.
            let video = media?.child("video")?.children("track") ?? []
            for track in video + tracks {
                for item in track.children("clipitem") {
                    var links: [Int: Set<String>] = [:]
                    for link in item.children("link") where link.value("mediatype")?.lowercased() == "audio" {
                        guard let id = link.value("linkclipref"), let group = link.value("groupindex").flatMap(Int.init),
                              group > 0 else { continue }
                        links[group, default: []].insert(id)
                    }
                    for (number, members) in links {
                        let group = Group(number: number, members: members.sorted())
                        for id in members {
                            if let other = groups[id], other != group { conflicts.insert(id) }
                            groups[id] = group
                        }
                    }
                }
            }
            for track in tracks {
                for item in track.children("clipitem") {
                    guard let file = item.child("file")?["id"] else { continue }
                    let enabled = track.value("enabled")?.uppercased() != "FALSE" && item.value("enabled")?.uppercased() != "FALSE"
                    filesUsed[file, default: []].append((item, enabled))
                }
            }
            struct Pair: Hashable {
                let group: Group?
                let source: Int
                let times: [String?]
            }
            var routes: [ObjectIdentifier: AudioRoute] = [:]
            for (file, uses) in filesUsed {
                let audio = files[file]?.child("media")?.children("audio") ?? []
                let widths = audio.map { $0.value("channelcount").flatMap(Int.init) ?? 0 }
                let grouped = uses.contains { $0.piece["id"].flatMap { groups[$0] } != nil }
                var channels: [(source: Int, side: Int)] = []
                if grouped && widths.allSatisfy({ (1...2).contains($0) }) {
                    for (i, count) in widths.enumerated() { for side in 0..<count { channels.append((i, side)) } }
                }
                var pairs: [Pair: [(item: XMLNode, side: Int, enabled: Bool)]] = [:]
                for (item, enabled) in uses {
                    let target = ObjectIdentifier(item)
                    let index = item.child("sourcetrack")?.value("trackindex")
                    let times = ["start", "end", "in", "out"].map { item.value($0) }
                    guard grouped else {
                        if widths.count == 1, let index, let width = widths.first, width > 0,
                           !(1...width).contains(Int(index) ?? 0) { routes[target] = .mute }
                        // Old exports can represent a single stereo source as
                        // two ungrouped strips. A repeated index (including two
                        // identical exports of stream 1) is an independent mix.
                        if widths == [2], let n = index.flatMap(Int.init), (1...2).contains(n) {
                            let pair = Pair(group: nil, source: 0, times: times)
                            pairs[pair, default: []].append((item, n - 1, enabled))
                        }
                        continue
                    }
                    // Grouped indexes address flattened channels. Without every
                    // width, even index 2 could be the right side of source 1.
                    routes[target] = .mute
                    guard let n = index.flatMap(Int.init), n > 0, n <= channels.count else { continue }
                    let (source, side) = channels[n - 1]
                    if widths[source] == 1 {
                        routes[target] = .source(source)
                        continue
                    }
                    guard let id = item["id"], !conflicts.contains(id),
                          let group = groups[id], group.members.count == 2 else { continue }
                    let pair = Pair(group: group, source: source, times: times)
                    pairs[pair, default: []].append((item, side, enabled))
                }
                for (pair, parts) in pairs {
                    guard parts.count == 2, let left = parts.first(where: { $0.side == 0 })?.item,
                          let right = parts.first(where: { $0.side == 1 })?.item else { continue }
                    // A surviving half cannot play both sides. This also
                    // covers legacy pairs split across enabled/muted tracks.
                    routes[ObjectIdentifier(left)] = .mute
                    routes[ObjectIdentifier(right)] = .mute
                    guard parts.allSatisfy(\.enabled), pair.group == nil || left["id"] != right["id"],
                          XMEMLImporter.rate(left) == XMEMLImporter.rate(right) else { continue }
                    if !Self.sameFilters(left, right) {
                        // FCP 7 can put the pair's shared level on channel one.
                        // Never discard a level on the other side or a timed edit.
                        guard pair.group == nil, Self.hasOnlyStaticLevel(left), right.children("filter").isEmpty else { continue }
                        builder.warn("An ungrouped stereo pair used the first channel’s level. Check the mix.")
                    }
                    routes[ObjectIdentifier(left)] = .source(pair.source)
                    routes[ObjectIdentifier(right)] = .duplicate
                    builder.warn("Two channels were merged into one stereo clip.")
                }
            }
            for (i, track) in tracks.enumerated() { readTrack(track, video: false, key: i, routes: routes) }
        }

        static func hasOnlyStaticLevel(_ item: XMLNode) -> Bool {
            let filters = item.children("filter")
            guard filters.count == 1, let effect = filters[0].child("effect"),
                  effect.value("effectid")?.lowercased() == "audiolevels" else { return false }
            let params = effect.children("parameter")
            guard params.count == 1, params[0].value("parameterid")?.lowercased() == "level",
                  params[0].children("keyframe").isEmpty, let value = params[0].value("value").flatMap(Double.init)
            else { return false }
            return value.isFinite && value >= 0
        }

        /// Independent channel gain or timing would be lost by folding two
        /// different strips into one. Untouched stereo pairs usually have none.
        static func sameFilters(_ left: XMLNode, _ right: XMLNode) -> Bool {
            func same(_ a: XMLNode, _ b: XMLNode) -> Bool {
                a.name == b.name && a.attributes == b.attributes && a.text == b.text &&
                    a.children.elementsEqual(b.children, by: same)
            }
            return left.children("filter").elementsEqual(right.children("filter"), by: same)
        }

        mutating func readTrack(_ track: XMLNode, video: Bool, key: Int,
                                routes: [ObjectIdentifier: AudioRoute] = [:]) {
            var draft = ImportBuilder.TrackDraft()
            if track.value("enabled")?.uppercased() == "FALSE" { if video { draft.hidden = true } else { draft.muted = true } }
            if track.value("locked")?.uppercased() == "TRUE" { draft.locked = true }
            if video { builder.video[key] = draft } else { builder.audio[key] = draft }

            let items = track.children.filter { ["clipitem", "transitionitem", "generatoritem"].contains($0.name) }
            func cut(_ i: Int) -> Cut? {
                guard items.indices.contains(i), items[i].name == "transitionitem" else { return nil }
                let t = items[i]
                let r = XMEMLImporter.rate(t) ?? rate
                guard let s = XMEMLImporter.int(t, "start"), let e = XMEMLImporter.int(t, "end") else { return nil }
                let (s2, e2) = (frames(s, from: r), frames(e, from: r))
                let alignment = t.value("alignment")?.lowercased() ?? "center"
                let at = alignment.hasPrefix("start") ? s2 : alignment.hasPrefix("end") ? e2 : (s2 + e2) / 2
                let name = t.path(["effect", "name"])?.text ?? t.path(["effect", "effectid"])?.text ?? ""
                let kind = FCPXMLImporter.Reader.transitionKind(named: name.trimmingCharacters(in: .whitespacesAndNewlines)) { builder.warn($0) }
                return Cut(start: s2, end: e2, cut: at, kind: kind, alignment: alignment)
            }
            for (i, item) in items.enumerated() where item.name != "transitionitem" {
                let label = "\u{201C}\(item.value("name") ?? "clip")\u{201D}"
                if item.value("enabled")?.uppercased() == "FALSE" {
                    builder.warn("The disabled clip \(label) was left out.")
                    continue
                }
                let r = XMEMLImporter.rate(item) ?? rate
                let before = cut(i - 1), after = cut(i + 1)
                guard var s = XMEMLImporter.int(item, "start"), var e = XMEMLImporter.int(item, "end") else { continue }
                let explicit = s >= 0 && e >= 0
                s = s < 0 ? (before?.cut ?? -1) : frames(s, from: r)
                e = e < 0 ? (after?.cut ?? -1) : frames(e, from: r)
                if s < 0, e >= 0, let i0 = XMEMLImporter.int(item, "in"), let o0 = XMEMLImporter.int(item, "out") { s = e - (o0 - i0) }
                if e < 0, s >= 0, let i0 = XMEMLImporter.int(item, "in"), let o0 = XMEMLImporter.int(item, "out") { e = s + (o0 - i0) }
                guard s >= 0, e > s else { continue }
                var raw: ImportBuilder.RawClip
                if item.name == "generatoritem" {
                    guard let title = generatorTitle(item, label: label) else { continue }
                    raw = ImportBuilder.RawClip(media: nil, title: title, name: label, start: ImportTime.frames(s, rate),
                                                duration: ImportTime.frames(e - s, rate))
                } else {
                    guard let key = mediaKey(item, label: label) else { continue }
                    raw = ImportBuilder.RawClip(media: key, name: label, start: ImportTime.frames(s, rate),
                                                duration: ImportTime.frames(e - s, rate))
                    let inFrame = XMEMLImporter.int(item, "in") ?? 0, outFrame = XMEMLImporter.int(item, "out") ?? (inFrame + e - s)
                    var speed = 1.0
                    var source = ImportTime.frames(max(0, inFrame), r)
                    if let percent = filterValue(item, effect: "timeremap", parameter: "speed", label: label), percent != 0 {
                        speed = ImportTime.speed(percent / 100)
                        if percent < 0 || filterValue(item, effect: "timeremap", parameter: "reverse", label: label) == 1 {
                            raw.reversed = true
                        }
                        // Premiere can count in and out in retimed frames. A
                        // short source-frame cut can round to that same length.
                        let timeline = Double(frames(e - s, to: r))
                        let span = Double(outFrame - inFrame)
                        let sourceFrames = span == timeline && item.children("appspecificdata").contains {
                            $0.value("appname") == "Destinova Studio" &&
                                $0.value("data") == XMEMLExporter.sourceFrames(inFrame, outFrame, percent: percent)
                        }
                        if !sourceFrames, abs(span - timeline * speed) > abs(span - timeline) {
                            source = source.scaled(by: speed)
                        }
                    } else if explicit, outFrame > inFrame, frames(outFrame - inFrame, from: r) != e - s {
                        speed = ImportTime.speed(Double(frames(outFrame - inFrame, from: r)) / Double(e - s))
                    }
                    if !video {
                        switch routes[ObjectIdentifier(item)] {
                        case .duplicate: continue
                        case .mute: raw.muted = true
                        case .source(let index): raw.audioStream = index == 0 ? nil : index
                        case nil:
                            if let streams = builder.media(for: key)?.audioStreams, streams.count > 1 {
                                if let index = item.child("sourcetrack")?.value("trackindex").flatMap(Int.init),
                                   index > 0, index <= streams.count {
                                    raw.audioStream = index == 1 ? nil : index - 1
                                } else { raw.muted = true }
                            }
                        }
                        if raw.muted { builder.warn("The microphone for \(label) is unclear. Its audio was muted.") }
                    }
                    raw.sourceStart = source
                    raw.speed = speed
                    if let level = filterValue(item, effect: "audiolevels", parameter: "level", label: label, animated: true) { raw.volume = level }
                    if let opacity = filterValue(item, effect: "opacity", parameter: "opacity", label: label, animated: true) { raw.opacity = opacity / 100 }
                    raw.keyframes.volume = filterKeyframes(item, effect: "audiolevels", parameter: "level") { $0 }
                    raw.keyframes.opacity = filterKeyframes(item, effect: "opacity", parameter: "opacity") { $0 / 100 }
                    if let motion = basicMotion(item, label: label) { raw.transform = motion }
                    otherFilters(item, label: label)
                }
                // Transitions on each side: between two clips, or from or to nothing (a fade).
                if let b = before {
                    let length = ImportTime.frames(b.end - b.start, rate)
                    let fromClip = items.indices.contains(i - 2) && items[i - 2].name != "transitionitem"
                    if b.alignment == "end-black" {
                        // The clip before fades out to black, right before this one: not a way in to this one.
                    } else if fromClip && !b.alignment.hasPrefix("start") { raw.transitionIn = Transition(kind: b.kind, duration: length) }
                    else { raw.fadeIn = length }
                }
                if let a = after {
                    let toClip = items.indices.contains(i + 2) && items[i + 2].name != "transitionitem"
                    if !toClip || a.alignment.hasPrefix("end") { raw.fadeOut = ImportTime.frames(a.end - a.start, rate) }
                }
                if video { builder.add(raw, video: key) } else { builder.add(raw, audio: key) }
            }
        }

        /// Frames at another rate counted in the sequence's frames.
        func frames(_ n: Int64, from r: FrameRate) -> Int64 {
            r == rate ? n : Int64((Double(n) * rate.framesPerSecond / r.framesPerSecond).rounded())
        }
        func frames(_ n: Int64, to r: FrameRate) -> Int64 {
            r == rate ? n : Int64((Double(n) * r.framesPerSecond / rate.framesPerSecond).rounded())
        }

        mutating func mediaKey(_ item: XMLNode, label: String) -> String? {
            if let seq = item.child("sequence") { return nestedSequence(seq, label: label) }
            guard let ref = item.child("file"), let id = ref["id"], let file = files[id] ?? (ref.children.isEmpty ? nil : ref) else {
                builder.warn("The clip \(label) has no file and was left out.")
                return nil
            }
            let key = "file:" + id
            if builder.hasMedia(key) { return key }
            let path = file.value("pathurl") ?? ""
            let original = ImportedMedia.fileName(in: path)
            let fileName = file.value("name") ?? original ?? ""
            let ext = ((original ?? fileName) as NSString).pathExtension.lowercased()
            if ["prtl", "aegraphic", "mogrt", "prgraphic"].contains(ext) {
                builder.warn("The Premiere title or graphic \(label) can't be read; it was left out.")
                return nil
            }
            var d = ImportBuilder.MediaDraft(key: key, name: fileName.isEmpty ? (item.value("name") ?? "Media") : fileName, path: path)
            // A single stereo source is often repeated on tracks 1 and 2.
            // Only distinct audio elements identify distinct file sources.
            if let audio = file.child("media")?.children("audio"),
               audio.count > 1 || audio.first?.value("channelcount") == "1" {
                d.audioStreams = audio.enumerated().map { index, element in
                    let width = element.value("channelcount").flatMap(Int.init) ?? 0
                    return MediaAudioStream(index: index, channels: (1...64).contains(width) ? width : 0)
                }
            }
            let fileRate = XMEMLImporter.rate(file)
            let hasVideo = file.path(["media", "video"]) != nil, hasAudio = file.path(["media", "audio"]) != nil
            d.kind = ImportBuilder.looksLikeImage(original ?? fileName) ? .image
                : hasVideo ? .video : hasAudio ? .audio : nil
            if d.kind != .image, let n = XMEMLImporter.int(file, "duration"), n > 0 {
                d.duration = ImportTime.frames(n, fileRate ?? rate)
            }
            if hasVideo || hasAudio { d.hasAudio = hasAudio }
            let chars = file.path(["media", "video", "samplecharacteristics"])
            d.width = Int(XMEMLImporter.int(chars, "width") ?? 0)
            d.height = Int(XMEMLImporter.int(chars, "height") ?? 0)
            if hasVideo { d.frameRate = XMEMLImporter.rate(chars) ?? fileRate }
            d.reel = file.path(["timecode", "reel"])?.value("name")
            builder.addMedia(d)
            return key
        }

        /// A nested sequence, read once into a sequence of its own (a compound clip here); its media's key.
        mutating func nestedSequence(_ ref: XMLNode, label: String) -> String? {
            let id = ref["id"]
            guard let content = ref.child("media") != nil ? ref : id.flatMap({ sequencesByID[$0] }) else {
                builder.warn("The nested sequence \(label) wasn't brought in.")
                return nil
            }
            // One without an id can't be referred to again: a key of its own.
            if id == nil { anonymous += 1 }
            let key = "sequence:" + (id ?? "#\(anonymous)")
            if builder.hasMedia(key) { return key }
            guard !reading.contains(key) else {
                builder.warn("The nested sequence \(label) holds itself; it was left out.")
                return nil
            }
            reading.insert(key)
            let (outerVideo, outerAudio) = (builder.video, builder.audio)
            builder.video = [:]
            builder.audio = [:]
            let media = content.child("media")
            for (i, track) in (media?.child("video")?.children("track") ?? []).enumerated() { readTrack(track, video: true, key: i) }
            readAudio(media)
            let name = content.value("name").flatMap { $0.isEmpty ? nil : $0 } ?? "Nested sequence"
            let hasAudio = builder.audio.values.contains { !$0.clips.isEmpty }
            builder.sequences.append(ImportBuilder.SequenceDraft(key: key, name: name, video: builder.video, audio: builder.audio))
            (builder.video, builder.audio) = (outerVideo, outerAudio)
            reading.remove(key)
            var d = ImportBuilder.MediaDraft(key: key, name: name)
            d.kind = .sequence
            d.duration = XMEMLImporter.int(content, "duration").map { ImportTime.frames(max(0, $0), rate) }
            d.width = builder.settings.width
            d.height = builder.settings.height
            d.frameRate = rate
            d.hasAudio = hasAudio
            builder.addMedia(d)
            return key
        }

        /// A setting's value from a filter, e.g. the speed of `timeremap` (keyframed values: the first one, and a
        /// warning unless `animated`: the keyframes are read by `filterKeyframes`).
        mutating func filterValue(_ item: XMLNode, effect: String, parameter: String, label: String,
                                  animated: Bool = false) -> Double? {
            for filter in item.children("filter") where filter.value("enabled")?.uppercased() != "FALSE" {
                guard let fx = filter.child("effect"), fx.value("effectid")?.lowercased() == effect else { continue }
                for p in fx.children("parameter") where p.value("parameterid")?.lowercased() == parameter {
                    let keyframes = p.children("keyframe")
                    if keyframes.count > 1, !animated { builder.warn("Changes over time to \(fx.value("name") ?? effect) on \(label) weren't brought in.") }
                    let text = p.value("value") ?? keyframes.first?.value("value")
                    if let text, text.uppercased() == "TRUE" { return 1 }
                    if let text, text.uppercased() == "FALSE" { return 0 }
                    return text.flatMap(Double.init)
                }
            }
            return nil
        }

        /// A filter setting's keyframes, at the clip's source times (`when` counts the sequence's frames from the
        /// start of the file, as the exporter writes them), straight lines between them. None for one keyframe or
        /// none.
        func filterKeyframes(_ item: XMLNode, effect: String, parameter: String, value: (Double) -> Double) -> [Keyframe] {
            for filter in item.children("filter") where filter.value("enabled")?.uppercased() != "FALSE" {
                guard let fx = filter.child("effect"), fx.value("effectid")?.lowercased() == effect else { continue }
                for p in fx.children("parameter") where p.value("parameterid")?.lowercased() == parameter {
                    var list: [Keyframe] = []
                    for k in p.children("keyframe") {
                        guard let when = k.value("when").flatMap({ Int64($0) }), let v = k.value("value").flatMap(Double.init),
                              v.isFinite else { continue }
                        list.append(Keyframe(time: ImportTime.frames(max(0, when), rate), value: value(v)))
                    }
                    list.sort { $0.time < $1.time }
                    // Two at the same time: the later in the file.
                    var out: [Keyframe] = []
                    for k in list { if out.last?.time == k.time { out[out.count - 1] = k } else { out.append(k) } }
                    return out.count > 1 ? out : []
                }
            }
            return []
        }

        /// Basic Motion's place, size and turn, as the exporter writes them (centre in frame shares, scale in
        /// percent). nil when there is none; keyframed ones keep their first value, with a warning.
        mutating func basicMotion(_ item: XMLNode, label: String) -> ClipTransform? {
            for filter in item.children("filter") where filter.value("enabled")?.uppercased() != "FALSE" {
                guard let fx = filter.child("effect"), fx.value("effectid")?.lowercased() == "basic" else { continue }
                var t = ClipTransform.identity
                var animated = false
                for p in fx.children("parameter") {
                    if p.children("keyframe").count > 1 { animated = true }
                    let first = p.children("keyframe").first
                    func number(_ n: XMLNode?) -> Double? { n?.value("value").flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }
                    switch p.value("parameterid")?.lowercased() {
                    case "scale": if let v = number(p) ?? number(first) { t.scale = v / 100 }
                    case "rotation": if let v = number(p) ?? number(first) { t.rotation = v }
                    case "center":
                        let value = p.child("value") ?? first?.child("value")
                        if let h = value?.value("horiz").flatMap(Double.init), h.isFinite { t.x = h }
                        if let v = value?.value("vert").flatMap(Double.init), v.isFinite { t.y = v }
                    default: break
                    }
                }
                if animated { builder.warn("Changes over time to the position, size and turn of \(label) weren't brought in.") }
                return t
            }
            return nil
        }

        mutating func otherFilters(_ item: XMLNode, label: String) {
            for filter in item.children("filter") where filter.value("enabled")?.uppercased() != "FALSE" {
                guard let fx = filter.child("effect") else { continue }
                let id = fx.value("effectid")?.lowercased() ?? ""
                if ["timeremap", "audiolevels", "opacity", "audiopan"].contains(id) { continue }
                // Basic Motion is read by `basicMotion`.
                if id == "basic" { continue }
                builder.warn("The effect \u{201C}\(fx.value("name") ?? id)\u{201D} on \(label) wasn't brought in.")
            }
        }

        /// Final Cut Pro 7's text generators become titles; other generators (colour mattes, slugs) aren't supported.
        mutating func generatorTitle(_ item: XMLNode, label: String) -> TitleContent? {
            guard let fx = item.child("effect") else { return nil }
            let params = fx.children("parameter")
            func param(_ id: String) -> XMLNode? { params.first { $0.value("parameterid")?.lowercased() == id } }
            guard let words = param("str")?.value("value") else {
                builder.warn("The generator \(label) isn't supported and was left out.")
                return nil
            }
            var title = TitleContent(text: words.replacingOccurrences(of: "\r", with: "\n"))
            if let font = param("fontname")?.value("value"), !font.isEmpty { title.fontName = font.replacingOccurrences(of: " ", with: "") }
            // Final Cut Pro 7's text sizes are points on a 480-high frame.
            if let size = param("fontsize")?.value("value").flatMap(Double.init) { title.size = size / 480 }
            if let c = param("fontcolor")?.child("value") {
                func part(_ n: String) -> Double { (c.value(n).flatMap(Double.init) ?? 255) / 255 }
                title.color = RGBA(part("red"), part("green"), part("blue"), part("alpha"))
            }
            switch param("alignment")?.value("value") {
            case "1": title.alignment = .leading
            case "3": title.alignment = .trailing
            default: title.alignment = .center
            }
            return title
        }
    }
}
