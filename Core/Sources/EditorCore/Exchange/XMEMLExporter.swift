import Foundation

/// Writes Final Cut Pro 7 XML (`xmeml` version 4) as Premiere Pro imports it, the reverse of `XMEMLImporter`.
///
/// Times are whole frames at a `timebase` (with `ntsc` for the 1000/1001 rates). Each track keeps its clips:
/// `clipitem`s with `start`/`end` on the timeline and `in`/`out` in the file, a `generatoritem` for a title, and
/// `transitionitem`s centred on cuts (the clips beside one have -1 for that edge, as Final Cut Pro 7 writes it) or
/// from and to black for fades. Each file is described in full once and referred to by id after that; a picture
/// and its sound are linked with `link` elements.
enum XMEMLExporter {
    // Clip-local metadata. A later editor can keep the tag while changing the
    // timing, so bind it to the actual in, out and speed written in this file.
    static func sourceFrames(_ start: Int64, _ end: Int64, percent: Double) -> String {
        "source-frames-v1 \(start) \(end) \(FCPXMLExporter.Writer.number(percent))"
    }

    static func write(_ context: inout ExchangeContext) -> String {
        var writer = Writer(context: context)
        let text = writer.document()
        context = writer.context
        return text
    }

    struct Writer {
        var context: ExchangeContext
        let timebase: Int64
        let ntsc: Bool
        var fileIDs: [UUID: String] = [:]
        var sequenceIDs: [String: String] = [:]
        var nextClip = 1, nextFile = 1, nextSequence = 1
        var usedEnd: [UUID: Time] = [:]

        init(context: ExchangeContext) {
            self.context = context
            let rate = context.project.settings.frameRate
            if rate.denominator == 1001, rate.numerator % 1000 == 0 {
                timebase = rate.numerator / 1000; ntsc = true
            } else if rate.denominator == 1 {
                timebase = rate.numerator; ntsc = false
            } else {
                timebase = max(1, Int64(rate.framesPerSecond.rounded())); ntsc = false
                self.context.warnings.note("Final Cut Pro 7 XML has no \(FCPXMLExporter.Writer.number(rate.framesPerSecond)) fps; \(timebase) fps is written", nil)
            }
            for clip in context.project.everyClip {
                usedEnd[clip.mediaID] = max(usedEnd[clip.mediaID] ?? .zero, clip.sourceStart + clip.sourceDuration)
            }
        }

        var project: Project { context.project }

        /// A time in whole frames of the timebase.
        func frames(_ t: Time) -> Int64 {
            let n = Double(ntsc ? timebase * 1000 : timebase), d = ntsc ? 1001.0 : 1.0
            return Int64((Double(t.flicks) * n / (Double(Time.perSecond) * d)).rounded())
        }

        func rateNode() -> XMLOut {
            let r = XMLOut("rate")
            r.add("timebase", "\(timebase)")
            r.add("ntsc", ntsc ? "TRUE" : "FALSE")
            return r
        }

        var dropFrame: Bool { ntsc && timebase % 30 == 0 }

        mutating func document() -> String {
            let root = XMLOut("xmeml", [("version", "4")])
            root.add(sequence(context.timeline(project.tracks), name: project.name, key: "main", markers: project.markers))
            return root.document(doctype: "xmeml")
        }

        // MARK: Sequences

        struct Place { var id: String; var video: Bool; var track: Int; var index: Int }

        /// A clipitem can select one source track. Expand a mix on parallel
        /// tracks with the original timing and gain rather than drop microphones.
        mutating func separateMixes(_ input: [Track]) -> [Track] {
            var result = input
            for t in input.indices where input[t].kind == .audio {
                var extra: [Track] = []
                for c in input[t].clips.indices {
                    let clip = input[t].clips[c]
                    guard clip.playsAllAudioStreams, let item = project.mediaItem(clip.mediaID),
                          item.audioStreamCount > 1 else { continue }
                    context.warnings.note("Mixed microphones are on separate tracks. Check the mix", item.name)
                    result[t].clips[c].audioStream = nil
                    for i in 1..<item.audioStreamCount {
                        if extra.count < i {
                            var track = input[t]
                            track.id = UUID()
                            track.clips = []
                            extra.append(track)
                        }
                        var part = clip
                        part.id = UUID()
                        part.audioStream = i
                        extra[i - 1].clips.append(part)
                    }
                }
                result += extra
            }
            return result
        }

        mutating func sequence(_ input: [Track], name: String, key: String, markers: [Marker]) -> XMLOut {
            let tracks = separateMixes(input)
            let id = "sequence-\(nextSequence)"
            nextSequence += 1
            sequenceIDs[key] = id
            let length = tracks.map(\.end).max() ?? .zero
            let seq = XMLOut("sequence", [("id", id)])
            seq.add("name", name)
            seq.add("duration", "\(frames(length))")
            seq.add(rateNode())
            let tc = seq.element("timecode")
            tc.add(rateNode())
            let hourFrames = timebase * 3600 - (dropFrame ? timebase / 15 * 54 : 0)
            let startFrame = Int64(context.options.startHour) * hourFrames
            tc.add("string", EDLExporter.timecode(startFrame, perSecond: timebase, drop: dropFrame))
            tc.add("frame", "\(startFrame)")
            tc.add("displayformat", dropFrame ? "DF" : "NDF")

            // Every clip's id and place first, for the links.
            var places: [UUID: Place] = [:]
            var counts: [TrackKind: Int] = [:]
            for track in tracks {
                counts[track.kind, default: 0] += 1
                var index = 0
                for clip in track.clips where writable(clip) {
                    index += 1
                    places[clip.id] = Place(id: "clipitem-\(nextClip)", video: track.kind == .video, track: counts[track.kind]!, index: index)
                    nextClip += 1
                }
            }
            var groups: [UUID: [Clip]] = [:]
            for track in tracks { for clip in track.clips where places[clip.id] != nil { if let l = clip.linkID { groups[l, default: []].append(clip) } } }

            let media = seq.element("media")
            let video = media.element("video")
            let chars = video.element("format").element("samplecharacteristics")
            chars.add(rateNode())
            chars.add("width", "\(project.settings.width)")
            chars.add("height", "\(project.settings.height)")
            chars.add("anamorphic", "FALSE")
            chars.add("pixelaspectratio", "square")
            chars.add("fielddominance", "none")
            let audio = media.element("audio")
            audio.add("numOutputChannels", "2")
            let audioChars = audio.element("format").element("samplecharacteristics")
            audioChars.add("depth", "16")
            audioChars.add("samplerate", "48000")
            for (t, track) in tracks.enumerated() {
                let node = self.track(t, in: tracks, places: places, groups: groups)
                (track.kind == .video ? video : audio).add(node)
            }
            for marker in markers {
                let m = seq.element("marker")
                m.add("comment", "")
                m.add("name", marker.name)
                m.add("in", "\(frames(marker.time))")
                m.add("out", "-1")
            }
            return seq
        }

        func writable(_ clip: Clip) -> Bool {
            guard let item = project.mediaItem(clip.mediaID) else { return false }
            return item.kind != .adjustment
        }

        mutating func track(_ t: Int, in tracks: [Track], places: [UUID: Place], groups: [UUID: [Clip]]) -> XMLOut {
            let track = tracks[t]
            let node = XMLOut("track")
            if track.kind == .audio {
                let mono = !track.clips.isEmpty && track.clips.allSatisfy { clip in
                    guard let widths = project.mediaItem(clip.mediaID)?.exchangeChannelCounts,
                          widths.indices.contains(clip.audioStreamIndex) else { return false }
                    return widths[clip.audioStreamIndex] == 1
                }
                node.set("premiereTrackType", mono ? "Mono" : "Stereo")
            }
            let played = context.transitions(tracks, track: t)
            for clip in track.clips where !writable(clip) {
                context.warnings.note("Adjustment layers aren't in the file", context.label(clip))
            }
            let clips = track.clips.filter { places[$0.id] != nil }
            let audioTrack = track.kind == .audio
            for (i, clip) in clips.enumerated() {
                let previous = i > 0 ? clips[i - 1] : nil
                let next = i + 1 < clips.count ? clips[i + 1] : nil
                let into = played[clip.id].flatMap { $0.outgoing.id == previous?.id && previous?.end == clip.start ? $0 : nil }
                let outOf = next.flatMap { n in played[n.id].flatMap { $0.outgoing.id == clip.id && clip.end == n.start ? $0 : nil } }
                if let into {
                    node.add(transitionItem(from: into.window.start, to: into.window.end, alignment: "center", kind: into.kind,
                                            audio: audioTrack, clip: clip))
                } else if clip.fadeIn > .zero {
                    node.add(transitionItem(from: clip.start, to: clip.start + clip.fadeIn, alignment: "start-black",
                                            kind: .crossDissolve, audio: audioTrack, clip: clip))
                }
                node.add(clipItem(clip, track: track, place: places[clip.id]!, start: into == nil ? frames(clip.start) : -1,
                                  end: outOf == nil ? frames(clip.end) : -1,
                                  links: clip.linkID.flatMap { groups[$0] }.map { $0.compactMap { places[$0.id] } } ?? []))
                if outOf == nil, clip.fadeOut > .zero {
                    node.add(transitionItem(from: clip.end - clip.fadeOut, to: clip.end, alignment: "end-black",
                                            kind: .crossDissolve, audio: audioTrack, clip: clip))
                }
            }
            node.add("enabled", (track.kind == .video ? track.hidden : track.muted) ? "FALSE" : "TRUE")
            node.add("locked", track.locked ? "TRUE" : "FALSE")
            if track.kind == .audio, track.pan != 0 { context.warnings.note("Track pan isn't in the file", track.name) }
            return node
        }

        mutating func transitionItem(from start: Time, to end: Time, alignment: String, kind: TransitionKind, audio: Bool,
                                     clip: Clip) -> XMLOut {
            let t = XMLOut("transitionitem")
            t.add("start", "\(frames(start))")
            t.add("end", "\(frames(end))")
            t.add("alignment", alignment)
            t.add(rateNode())
            let fx = t.element("effect")
            if audio {
                fx.add("name", "Cross Fade (+3dB)")
                fx.add("effectid", "KGAudioTransCrossFade3dB")
                fx.add("effectcategory", "Audio Transitions")
                fx.add("effecttype", "transition")
                fx.add("mediatype", "audio")
            } else {
                var name = "Cross Dissolve"
                switch kind {
                case .crossDissolve: break
                case .dipToBlack: name = "Dip to Black"
                case .dipToWhite: name = "Dip to White"
                default:
                    context.warnings.note("Transitions other than dissolves and dips are written as cross dissolves", context.label(clip))
                }
                fx.add("name", name)
                fx.add("effectid", name)
                fx.add("effectcategory", "Dissolve")
                fx.add("effecttype", "transition")
                fx.add("mediatype", "video")
                fx.add("wipecode", "0")
                fx.add("wipeaccuracy", "100")
                fx.add("startratio", "0")
                fx.add("endratio", "1")
                fx.add("reverse", "FALSE")
            }
            return t
        }

        // MARK: Clips

        mutating func clipItem(_ clip: Clip, track: Track, place: Place, start: Int64, end: Int64, links: [Place]) -> XMLOut {
            let item = project.mediaItem(clip.mediaID)!
            let name = context.label(clip)
            let video = track.kind == .video
            let node = XMLOut(item.kind == .title ? "generatoritem" : "clipitem", [("id", place.id)])
            if item.hasFile { node.add("masterclipid", "masterclip-" + fileID(item).dropFirst("file-".count)) }
            node.add("name", name)
            let unavailable = !video && clip.audioStreamIndex > 0 && clip.audioStreamIndex >= item.audioStreamCount
            node.add("enabled", !clip.isEnabled || (!video && clip.muted) || unavailable ? "FALSE" : "TRUE")
            if !video, clip.muted { context.warnings.note("Muted clips are written as disabled clips", name) }

            let clipFrames = frames(clip.duration)
            var inFrame: Int64 = 0, outFrame = clipFrames, mediaFrames = clipFrames
            switch item.kind {
            case .video, .audio, .sequence:
                inFrame = frames(clip.sourceStart)
                // A one-frame J or L cut at half speed moves the source by
                // half a frame. Premiere XML only has whole-frame in points.
                if !clip.freeze, clip.isEnabled, project.settings.frameRate.snap(clip.sourceStart) != clip.sourceStart {
                    context.warnings.note("Premiere XML rounds source starts to whole frames. Check sync", name)
                }
                outFrame = clip.freeze ? inFrame + clipFrames : inFrame + max(1, frames(clip.sourceDuration))
                let length = item.kind == .sequence ? (project.nestedSequence(item.id)?.duration ?? item.duration) : item.duration
                mediaFrames = max(frames(max(length, usedEnd[item.id] ?? .zero)), outFrame)
            default: break
            }
            node.add("duration", "\(mediaFrames)")
            node.add(rateNode())
            node.add("start", "\(start)")
            node.add("end", "\(end)")
            node.add("in", "\(inFrame)")
            node.add("out", "\(outFrame)")

            switch item.kind {
            case .video, .audio, .image:
                node.add(file(item))
                if !video {
                    let source = node.element("sourcetrack")
                    source.add("mediatype", "audio")
                    let index = clip.audioStreamIndex
                    if unavailable { context.warnings.note("Unavailable microphone silenced", name) }
                    source.add("trackindex", String((index < item.audioStreamCount ? index : 0) + 1))
                }
            case .sequence:
                let key = clip.mediaID.uuidString + (clip.multicamAngle.map { "#\($0)" } ?? "")
                if let id = sequenceIDs[key] {
                    node.add(XMLOut("sequence", [("id", id)]))
                } else if let inner = context.sequenceTracks(of: clip) {
                    node.add(sequence(context.timeline(inner, nested: true), name: item.name, key: key, markers: []))
                }
            case .title:
                if let title = clip.title { node.add(generator(title)) }
            case .adjustment:
                break
            }

            // Speed.
            let speed = context.averageSpeed(clip)
            let retimed = item.kind == .video || item.kind == .audio || item.kind == .sequence
            if retimed, speed != 1 {
                // A one-frame edit can also span one whole source frame
                // after rounding. Length alone cannot identify its clock.
                if !clip.freeze, abs(speed) != 1, outFrame - inFrame == clipFrames {
                    let metadata = node.element("appspecificdata")
                    metadata.add("appname", "Destinova Studio")
                    metadata.add("data", XMEMLExporter.sourceFrames(inFrame, outFrame, percent: abs(speed) * 100))
                }
                node.add(filter("Time Remap", id: "timeremap", category: "motion", type: "motion", media: "video", parameters: [
                    parameter("variablespeed", "variablespeed", "0", min: "0", max: "1"),
                    parameter("speed", "speed", FCPXMLExporter.Writer.number(abs(speed) * 100), min: "-100000", max: "100000"),
                    parameter("reverse", "reverse", clip.reversed ? "TRUE" : "FALSE"),
                    parameter("frameblending", "frameblending", "FALSE"),
                ]))
            }
            if video {
                let tr = clip.transform
                if tr.x != 0 || tr.y != 0 || tr.scale != 1 || tr.rotation != 0 {
                    let center = XMLOut("parameter")
                    center.add("parameterid", "center")
                    center.add("name", "Center")
                    let value = center.element("value")
                    value.add("horiz", FCPXMLExporter.Writer.number(tr.x))
                    value.add("vert", FCPXMLExporter.Writer.number(tr.y))
                    node.add(filter("Basic Motion", id: "basic", category: "motion", type: "motion", media: "video", parameters: [
                        parameter("scale", "Scale", FCPXMLExporter.Writer.number(tr.scale * 100), min: "0", max: "1000"),
                        parameter("rotation", "Rotation", FCPXMLExporter.Writer.number(tr.rotation), min: "-8640", max: "8640"),
                        center,
                    ]))
                }
                if clip.transform.fit == .fill { context.warnings.note("Clips filling the frame are written fitted", name) }
                if clip.opacity != 1 || !clip.keyframes.opacity.isEmpty {
                    let p = parameter("opacity", "opacity", FCPXMLExporter.Writer.number(clip.opacity * 100), min: "0", max: "100")
                    addKeyframes(clip.keyframes.opacity, to: p) { FCPXMLExporter.Writer.number($0 * 100) }
                    node.add(filter("Opacity", id: "opacity", category: "motion", type: "motion", media: "video", parameters: [p]))
                }
                context.noteUnsupported(clip, kind: .video, rampsWritten: false, keyframesWritten: [.opacity], easedKeyframesWritten: false)
            } else {
                let gain = clip.volume * track.volume
                if gain != 1 || !clip.keyframes.volume.isEmpty {
                    let p = parameter("level", "Level", FCPXMLExporter.Writer.number(gain), min: "0", max: "3.98109")
                    addKeyframes(clip.keyframes.volume, to: p) { FCPXMLExporter.Writer.number($0 * track.volume) }
                    node.add(filter("Audio Levels", id: "audiolevels", category: "audiolevels", type: "audiolevels", media: "audio",
                                    parameters: [p]))
                }
                context.noteUnsupported(clip, kind: .audio, rampsWritten: false, keyframesWritten: [.volume], easedKeyframesWritten: false)
            }
            if links.count > 1 {
                for link in links {
                    let l = node.element("link")
                    l.add("linkclipref", link.id)
                    l.add("mediatype", link.video ? "video" : "audio")
                    l.add("trackindex", "\(link.track)")
                    l.add("clipindex", "\(link.index)")
                }
            }
            return node
        }

        /// Keyframes at the file's frames (`when`), as Final Cut Pro 7 counts them.
        func addKeyframes(_ list: [Keyframe], to parameter: XMLOut, value: (Double) -> String) {
            for k in list {
                let kf = parameter.element("keyframe")
                kf.add("when", "\(frames(k.time))")
                kf.add("value", value(k.value))
            }
        }

        mutating func fileID(_ item: MediaItem) -> String {
            if let id = fileIDs[item.id] { return id }
            let id = "file-\(nextFile)"
            nextFile += 1
            fileIDs[item.id] = id
            return id
        }

        /// The file in full the first time, by id after that.
        mutating func file(_ item: MediaItem) -> XMLOut {
            let id = fileID(item)
            let node = XMLOut("file", [("id", id)])
            if written.contains(item.id) { return node }
            written.insert(item.id)
            context.use(item)
            node.add("name", context.names[item.id] ?? item.name)
            node.add("pathurl", context.mediaURL(item))
            node.add(rateNode())
            if item.kind != .image { node.add("duration", "\(frames(max(item.duration, usedEnd[item.id] ?? .zero)))") }
            let media = node.element("media")
            if item.kind == .video || item.kind == .image {
                let chars = media.element("video").element("samplecharacteristics")
                if let r = item.frameRate, item.kind == .video {
                    let rate = chars.element("rate")
                    let ntscFile = r.denominator == 1001
                    rate.add("timebase", "\(ntscFile ? r.numerator / 1000 : Int64(r.framesPerSecond.rounded()))")
                    rate.add("ntsc", ntscFile ? "TRUE" : "FALSE")
                }
                if item.width > 0 { chars.add("width", "\(item.width)") }
                if item.height > 0 { chars.add("height", "\(item.height)") }
                chars.add("anamorphic", "FALSE")
                chars.add("pixelaspectratio", "square")
                chars.add("fielddominance", "none")
            }
            if FCPXMLExporter.Writer.hasAudio(item) {
                if item.audioStreamCount > 1, item.audioStreams?.contains(where: { !(1...64).contains($0.channels) }) == true {
                    context.warnings.note("Unknown microphone widths are written as mono. Check channel assignments", item.name)
                }
                for width in item.exchangeChannelCounts {
                    let audio = media.element("audio")
                    let chars = audio.element("samplecharacteristics")
                    chars.add("depth", "16")
                    chars.add("samplerate", "48000")
                    audio.add("channelcount", String(width))
                }
            }
            return node
        }
        var written = Set<UUID>()

        /// A title as Final Cut Pro 7's Text generator.
        func generator(_ title: TitleContent) -> XMLOut {
            let fx = XMLOut("effect")
            fx.add("name", "Text")
            fx.add("effectid", "Text")
            fx.add("effectcategory", "Text")
            fx.add("effecttype", "generator")
            fx.add("mediatype", "video")
            fx.add(parameter("str", "Text", title.uppercase ? title.text.uppercased() : title.text))
            fx.add(parameter("fontname", "Font", title.fontName))
            fx.add(parameter("fontsize", "Size", FCPXMLExporter.Writer.number(title.size * 480), min: "0", max: "1000"))
            let color = XMLOut("parameter")
            color.add("parameterid", "fontcolor")
            color.add("name", "Font Color")
            let value = color.element("value")
            func part(_ v: Double) -> String { "\(Int((min(max(v, 0), 1) * 255).rounded()))" }
            value.add("alpha", part(title.color.alpha))
            value.add("red", part(title.color.red))
            value.add("green", part(title.color.green))
            value.add("blue", part(title.color.blue))
            fx.add(color)
            fx.add(parameter("alignment", "Alignment",
                             title.alignment == .leading ? "1" : title.alignment == .trailing ? "3" : "2", min: "1", max: "3"))
            return fx
        }

        func filter(_ name: String, id: String, category: String, type: String, media: String, parameters: [XMLOut]) -> XMLOut {
            let f = XMLOut("filter")
            let fx = f.element("effect")
            fx.add("name", name)
            fx.add("effectid", id)
            fx.add("effectcategory", category)
            fx.add("effecttype", type)
            fx.add("mediatype", media)
            fx.add(parameters)
            return f
        }

        func parameter(_ id: String, _ name: String, _ value: String, min: String? = nil, max: String? = nil) -> XMLOut {
            let p = XMLOut("parameter")
            p.add("parameterid", id)
            p.add("name", name)
            if let min { p.add("valuemin", min) }
            if let max { p.add("valuemax", max) }
            p.add("value", value)
            return p
        }
    }
}
