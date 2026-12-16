import XCTest
@testable import EditorCore

/// Frames at 29.97.
private func fr(_ n: Int64, _ rate: FrameRate = .ntsc30) -> Time { rate.time(ofFrame: n) }

/// Writing a project for another editor (Exchange/), checked by reading it back with the importers.
final class ExchangeExportTests: XCTestCase {
    struct Sample {
        var project: Project
        var beach: MediaItem, city: MediaItem, song: MediaItem, logo: MediaItem
    }

    /// V1: Beach, City (dissolving in), Beach at double speed; V2: a logo; V3: a title. A1: the clips' sound;
    /// A2: a song fading in. Two markers.
    func sample(rate: FrameRate = .ntsc30) -> Sample {
        func f(_ n: Int64) -> Time { fr(n, rate) }
        var p = Project(name: "Trip & <Friends>", settings: ProjectSettings(width: 1920, height: 1080, frameRate: rate))
        let beach = MediaItem(name: "Beach", kind: .video, fileName: "0A1.mov", duration: f(1800), width: 1920, height: 1080,
                              frameRate: rate, hasAudio: true)
        let city = MediaItem(name: "City.mov", kind: .video, fileName: "0B2.mov", duration: f(1800), width: 1920, height: 1080,
                             frameRate: rate, hasAudio: true)
        let song = MediaItem(name: "song", kind: .audio, fileName: "0C3.m4a", duration: s(120), hasAudio: true)
        let logo = MediaItem(name: "logo", kind: .image, fileName: "0D4.png", duration: .zero, width: 800, height: 600)
        let title = MediaItem(name: "Hello", kind: .title, fileName: "", duration: .zero)
        p.media = [beach, city, song, logo, title]
        let l1 = UUID(), l2 = UUID(), l3 = UUID()
        let a = Clip(mediaID: beach.id, start: f(0), duration: f(150), sourceStart: f(30), linkID: l1)
        let b = Clip(mediaID: city.id, start: f(150), duration: f(90), sourceStart: f(300),
                     transitionIn: Transition(kind: .crossDissolve, duration: f(30)), linkID: l2)
        let c = Clip(mediaID: beach.id, start: f(300), duration: f(60), sourceStart: f(600), speed: 2, linkID: l3)
        var sa = a, sb = b, sc = c
        sa.id = UUID(); sb.id = UUID(); sc.id = UUID()
        sb.volume = 0.5
        var muted = [a, b, c]
        for i in muted.indices { muted[i].muted = true }
        var logoClip = Clip(mediaID: logo.id, start: f(60), duration: f(30))
        logoClip.transform = ClipTransform(x: 0.1, y: -0.2, scale: 0.5, rotation: 30)
        logoClip.opacity = 0.75
        var titleClip = Clip(mediaID: title.id, start: f(10), duration: f(40))
        titleClip.title = TitleContent(text: "Hello world", fontName: "HelveticaNeue-Bold", size: 0.1, color: RGBA(1, 0, 0))
        let music = Clip(mediaID: song.id, start: f(30), duration: f(120), sourceStart: .zero, fadeIn: f(15))
        p.tracks = [
            Track(kind: .video, name: "V1", clips: muted),
            Track(kind: .video, name: "V2", clips: [logoClip]),
            Track(kind: .video, name: "V3", clips: [titleClip]),
            Track(kind: .audio, name: "A1", clips: [sa, sb, sc]),
            Track(kind: .audio, name: "A2", clips: [music]),
        ]
        p.markers = [Marker(time: f(45), name: "Wave"), Marker(time: f(90), name: "Chapter", color: .orange)]
        XCTAssertEqual(p.problems(), [])
        return Sample(project: p, beach: beach, city: city, song: song, logo: logo)
    }

    /// Each clip as "name start+length @source ×speed" in frames, sorted; titles by their words.
    func clips(_ p: Project, _ kind: TrackKind, rate: FrameRate = .ntsc30) -> [String] {
        func n(_ t: Time) -> Int64 { Int64((Double(t.flicks) / Double(rate.frame.flicks)).rounded()) }
        var out: [String] = []
        for track in p.tracks {
            for clip in track.clips {
                // Sound: sound clips, and pictures that play their own (FCPXML's clips with picture and sound).
                let sounding = track.kind == .audio || (!clip.muted && p.hasSound(clip))
                guard kind == .video ? track.kind == .video : sounding else { continue }
                let item = p.mediaItem(clip.mediaID)!
                var name = clip.title?.text ?? item.name
                if (name as NSString).pathExtension.count == 3 { name = (name as NSString).deletingPathExtension }
                let source = item.kind == .image || item.kind == .title ? 0 : n(clip.sourceStart)
                out.append("\(name) \(n(clip.start))+\(n(clip.duration)) @\(source) x\(clip.speed)")
            }
        }
        return out.sorted()
    }

    func reimport(_ export: ExchangeExport, rate: FrameRate? = nil) throws -> ImportedProject {
        try ProjectImporter.importProject(data: export.data, fileName: export.fileName, frameRate: rate)
    }

    // MARK: FCPXML

    func testFCPXMLRoundTrip() throws {
        let sample = sample()
        let out = ExchangeExporter.export(sample.project, format: .fcpxml)
        XCTAssertEqual(out.fileName, "Trip & -Friends-.fcpxml")
        XCTAssertTrue(out.text.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(out.text.contains("frameDuration=\"1001/30000s\""))
        // Picture and sound as one clip: three clips on the primary storyline, no separate sound for them.
        XCTAssertEqual(out.text.components(separatedBy: "srcEnable=\"audio\"").count, 1)
        let back = try reimport(out)
        XCTAssertEqual(back.format, .fcpxml)
        XCTAssertEqual(back.project.name, "Trip & <Friends>")
        XCTAssertEqual(back.project.settings.frameRate, .ntsc30)
        XCTAssertEqual(back.project.settings.width, 1920)
        XCTAssertEqual(clips(back.project, .video), clips(sample.project, .video))
        XCTAssertEqual(clips(back.project, .audio), clips(sample.project, .audio))
        XCTAssertEqual(back.project.problems(), [])

        let p = back.project
        let city = p.videoTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.name == "City.mov" }!
        XCTAssertEqual(city.transitionIn?.kind, .crossDissolve)
        XCTAssertEqual(city.transitionIn?.duration, fr(30))
        XCTAssertEqual(city.volume, 0.5, accuracy: 0.001)
        let song = p.audioTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.kind == .audio }!
        XCTAssertEqual(song.fadeIn, fr(15))
        let logo = p.tracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.kind == .image }!
        XCTAssertEqual(logo.transform.scale, 0.5, accuracy: 0.001)
        XCTAssertEqual(logo.transform.x, 0.1, accuracy: 0.001)
        XCTAssertEqual(logo.transform.y, -0.2, accuracy: 0.001)
        XCTAssertEqual(logo.transform.rotation, 30, accuracy: 0.001)
        XCTAssertEqual(logo.opacity, 0.75, accuracy: 0.001)
        let title = p.tracks.flatMap(\.clips).compactMap(\.title).first!
        XCTAssertEqual(title.text, "Hello world")
        XCTAssertEqual(title.fontName, "HelveticaNeue-Bold")
        XCTAssertEqual(title.size, 0.1, accuracy: 0.0001)
        XCTAssertEqual(title.color, RGBA(1, 0, 0))
        XCTAssertEqual(p.markers.map(\.time), [fr(45), fr(90)])
        XCTAssertEqual(p.markers.map(\.name), ["Wave", "Chapter"])
        XCTAssertEqual(p.markers.map(\.color), [.blue, .orange])
        // Files by their own names, beside the file.
        XCTAssertEqual(Set(back.media.map(\.originalFileName)), ["Beach.mov", "City.mov", "song.m4a", "logo.png"])
        XCTAssertEqual(Set(out.media.map(\.exportedName)), ["Beach.mov", "City.mov", "song.m4a", "logo.png"])
        XCTAssertTrue(out.text.contains("src=\"Media/Beach.mov\""))
    }

    func testFCPXMLTimesAreExactAtNTSC() {
        let out = ExchangeExporter.export(sample().project, format: .fcpxml).text
        // 150 frames at 29.97 is 150150/30000 s; the sequence is 30000/1001-based, drop frame.
        XCTAssertTrue(out.contains("offset=\"150150/30000s\""))
        XCTAssertTrue(out.contains("duration=\"90090/30000s\""))
        XCTAssertTrue(out.contains("tcFormat=\"DF\""))
        // The dissolve is centred on the cut: 15 frames before it.
        XCTAssertTrue(out.contains("<transition name=\"Cross Dissolve\" offset=\"135135/30000s\" duration=\"30030/30000s\">"))

        let film = ExchangeExporter.export(sample(rate: .ntsc24).project, format: .fcpxml).text
        XCTAssertTrue(film.contains("frameDuration=\"1001/24000s\""))
        XCTAssertTrue(film.contains("offset=\"150150/24000s\""))
        let even = ExchangeExporter.export(sample(rate: .fps25).project, format: .fcpxml).text
        XCTAssertTrue(even.contains("frameDuration=\"1/25s\""))
        XCTAssertTrue(even.contains("offset=\"6s\""))   // frame 150
        XCTAssertTrue(even.contains("tcFormat=\"NDF\""))
    }

    func testFCPXMLRoundTripAtOtherRates() throws {
        for rate in [FrameRate.ntsc24, .fps25, .ntsc60, .fps24] {
            let sample = sample(rate: rate)
            let back = try reimport(ExchangeExporter.export(sample.project, format: .fcpxml))
            XCTAssertEqual(back.project.settings.frameRate, rate)
            XCTAssertEqual(clips(back.project, .video, rate: rate), clips(sample.project, .video, rate: rate), "\(rate)")
            XCTAssertEqual(clips(back.project, .audio, rate: rate), clips(sample.project, .audio, rate: rate), "\(rate)")
        }
    }

    func testFCPXMLSpeedReverseAndRamp() throws {
        var sample = sample()
        let v = sample.project.tracks[0].clips[0].id
        // Half speed: the clip plays 75 frames of its file.
        sample.project.tracks[0].clips[0].speed = 0.5
        sample.project.tracks[3].clips[0].speed = 0.5
        let out = ExchangeExporter.export(sample.project, format: .fcpxml)
        XCTAssertTrue(out.text.contains("<timept time=\"150150/30000s\" value=\"105105/30000s\" interp=\"linear\"/>"))
        let back = try reimport(out)
        XCTAssertEqual(clips(back.project, .video), clips(sample.project, .video))

        // Backwards: the file's piece is the same, and it comes back playing backwards.
        sample.project.tracks[0].clips[0].speed = 1
        sample.project.tracks[3].clips[0].speed = 1
        sample.project.tracks[0].clips[0].reversed = true
        let reversed = ExchangeExporter.export(sample.project, format: .fcpxml)
        XCTAssertTrue(reversed.text.contains("<timept time=\"0s\" value=\"180180/30000s\" interp=\"linear\"/>"))
        let backwards = try reimport(reversed)
        XCTAssertFalse(backwards.warnings.contains { $0.contains("backwards") })
        let first = backwards.project.videoTracks[0].clips.first { $0.start == .zero }!
        XCTAssertEqual(first.sourceStart, fr(30))
        XCTAssertTrue(first.reversed)
        XCTAssertEqual(first.speed, 1)

        // A ramp: many straight pieces.
        sample.project.tracks[0].clips[0].reversed = false
        _ = try sample.project.setSpeedRamp(v, [SpeedKey(time: .zero, speed: 1), SpeedKey(time: fr(149), speed: 2)])
        let ramp = ExchangeExporter.export(sample.project, format: .fcpxml).text
        XCTAssertGreaterThan(ramp.components(separatedBy: "<timept").count, 10)
    }

    func testFCPXMLLinksAndUnlinkedSound() throws {
        var sample = sample()
        // The sound of City moved later: picture and sound are separate clips, the picture silent.
        sample.project.tracks[3].clips[1].linkID = nil
        sample.project.tracks[0].clips[1].linkID = nil
        let out = ExchangeExporter.export(sample.project, format: .fcpxml)
        XCTAssertTrue(out.text.contains("srcEnable=\"video\""))
        XCTAssertTrue(out.text.contains("srcEnable=\"audio\""))
        let back = try reimport(out)
        XCTAssertEqual(clips(back.project, .audio), clips(sample.project, .audio))
        let city = back.project.videoTracks.flatMap(\.clips).first { back.project.mediaItem($0.mediaID)?.name == "City.mov" }!
        XCTAssertTrue(city.muted)

        // A video clip that plays its own sound (no linked sound clip) keeps it.
        var own = self.sample().project
        own.tracks[3].clips.removeAll()
        own.tracks[0].clips = own.tracks[0].clips.map { var c = $0; c.muted = false; c.linkID = nil; return c }
        let again = try reimport(ExchangeExporter.export(own, format: .fcpxml))
        XCTAssertEqual(clips(again.project, .audio).count, 4)   // three sounds and the song
    }

    func testFCPXMLNestedSequenceAsCompoundClip() throws {
        var sample = sample()
        let before = clips(sample.project, .video).filter { !$0.hasPrefix("Hello") && !$0.hasPrefix("logo") }
        let ids = sample.project.tracks[0].clips.prefix(2).map(\.id)
        let compound = try sample.project.nest(clipIDs: ids, name: "Opening")
        XCTAssertTrue(sample.project.isCompoundClip(sample.project.clip(compound)!))
        let out = ExchangeExporter.export(sample.project, format: .fcpxml)
        XCTAssertTrue(out.text.contains("<ref-clip ref="))
        XCTAssertTrue(out.text.contains("<media id="))
        XCTAssertTrue(out.text.contains("name=\"Opening\""))
        // It comes back as a compound clip of a sequence holding the same clips.
        let back = try reimport(out)
        XCTAssertEqual(back.warnings, [])
        XCTAssertEqual(back.project.problems(), [])
        let q = back.project
        let main = clips(q, .video).filter { !$0.hasPrefix("Hello") && !$0.hasPrefix("logo") }
        XCTAssertEqual(main, ["Beach 300+60 @600 x2.0", "Opening 0+240 @0 x1.0"])
        let opening = try XCTUnwrap(q.videoTracks.flatMap(\.clips).first { q.mediaItem($0.mediaID)?.name == "Opening" })
        XCTAssertTrue(q.isCompoundClip(opening))
        let inside = try XCTUnwrap(q.focused(on: opening.mediaID))
        XCTAssertEqual(clips(inside, .video), before.filter { !$0.contains("x2.0") })
        XCTAssertEqual(clips(inside, .audio), clips(sample.project.focused(on: sample.project.clip(compound)!.mediaID)!, .audio))
    }

    // MARK: Final Cut Pro 7 XML

    func testXMEMLRoundTrip() throws {
        let sample = sample()
        let out = ExchangeExporter.export(sample.project, format: .xmeml)
        XCTAssertEqual(out.fileName, "Trip & -Friends-.xml")
        XCTAssertTrue(out.text.contains("<xmeml version=\"4\">"))
        XCTAssertTrue(out.text.contains("<timebase>30</timebase>"))
        XCTAssertTrue(out.text.contains("<ntsc>TRUE</ntsc>"))
        XCTAssertTrue(out.text.contains("<pathurl>Media/Beach.mov</pathurl>"))
        // Beach is described once, then by id.
        XCTAssertEqual(out.text.components(separatedBy: "<pathurl>Media/Beach.mov</pathurl>").count, 2)
        let back = try reimport(out)
        XCTAssertEqual(back.format, .xmeml)
        XCTAssertEqual(back.project.settings.frameRate, .ntsc30)
        XCTAssertEqual(clips(back.project, .video), clips(sample.project, .video))
        XCTAssertEqual(clips(back.project, .audio), clips(sample.project, .audio))
        XCTAssertEqual(back.project.problems(), [])
        let p = back.project
        let city = p.videoTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.name == "City.mov" }!
        XCTAssertEqual(city.transitionIn?.duration, fr(30))
        let citySound = p.audioTracks.flatMap(\.clips).first { $0.mediaID == city.mediaID }!
        XCTAssertEqual(citySound.volume, 0.5, accuracy: 0.001)
        XCTAssertEqual(citySound.transitionIn?.duration, fr(30))
        let song = p.audioTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.kind == .audio }!
        XCTAssertEqual(song.fadeIn, fr(15))
        let logo = p.videoTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.kind == .image }!
        XCTAssertEqual(logo.opacity, 0.75, accuracy: 0.001)
        let title = p.videoTracks.flatMap(\.clips).compactMap(\.title).first!
        XCTAssertEqual(title.text, "Hello world")
        XCTAssertEqual(title.fontName, "HelveticaNeue-Bold")
        XCTAssertEqual(title.size, 0.1, accuracy: 0.0001)
        XCTAssertEqual(p.markers.map(\.time), [fr(45), fr(90)])
        XCTAssertEqual(p.markers.map(\.name), ["Wave", "Chapter"])
    }

    /// A typical project through Premiere XML and FCPXML and back: tracks, clips, speed, transitions, markers, a
    /// title, opacity and position, fades, and opacity and volume keyframes all come back, with nothing to warn about.
    func testATypicalProjectRoundTripsThroughPremiereAndFinalCutXML() throws {
        var p = sample().project
        // On City (its file from frame 300 on): opacity on the picture, volume on its sound.
        p.tracks[0].clips[1].keyframes.opacity = [Keyframe(time: fr(310), value: 1), Keyframe(time: fr(350), value: 0.2)]
        p.tracks[3].clips[1].keyframes.volume = [Keyframe(time: fr(310), value: 1), Keyframe(time: fr(350), value: 0.3)]
        struct Point: Equatable { var frame: Int64; var value: Double }
        func points(_ list: [Keyframe]) -> [Point] {
            list.map { Point(frame: $0.time.flicks / fr(1).flicks, value: ($0.value * 1000).rounded() / 1000) }
        }
        for format in [ExchangeFormat.xmeml, .fcpxml] {
            let out = ExchangeExporter.export(p, format: format)
            XCTAssertEqual(out.warnings, [], "\(format)")
            let back = try reimport(out)
            XCTAssertEqual(back.warnings, [], "\(format)")
            let q = back.project
            XCTAssertEqual(q.problems(), [])
            XCTAssertEqual(clips(q, .video), clips(p, .video), "\(format)")
            XCTAssertEqual(q.markers.map(\.time), [fr(45), fr(90)])
            XCTAssertEqual(q.markers.map(\.name), ["Wave", "Chapter"])
            let v = q.videoTracks
            let city = v[0].clips[1]
            XCTAssertEqual(city.transitionIn?.kind, .crossDissolve, "\(format)")
            XCTAssertEqual(city.transitionIn?.duration, fr(30), "\(format)")
            XCTAssertEqual(v[0].clips[2].speed, 2)
            XCTAssertEqual(points(city.keyframes.opacity), [Point(frame: 310, value: 1), Point(frame: 350, value: 0.2)], "\(format)")
            // The sound's volume: on City's own sound clip (Premiere), or on City itself (Final Cut keeps them together).
            let sound = q.audioTracks.flatMap(\.clips).first { $0.mediaID == city.mediaID } ?? city
            XCTAssertEqual(points(sound.keyframes.volume), [Point(frame: 310, value: 1), Point(frame: 350, value: 0.3)], "\(format)")
            let logo = v[1].clips[0]
            XCTAssertEqual(logo.opacity, 0.75, accuracy: 1e-9)
            XCTAssertEqual(logo.transform.x, 0.1, accuracy: 1e-6)
            XCTAssertEqual(logo.transform.y, -0.2, accuracy: 1e-6)
            XCTAssertEqual(logo.transform.scale, 0.5, accuracy: 1e-6)
            XCTAssertEqual(logo.transform.rotation, 30, accuracy: 1e-6)
            XCTAssertEqual(v[2].clips[0].title?.text, "Hello world")
            XCTAssertEqual(v[2].clips[0].title?.fontName, "HelveticaNeue-Bold")
            let song = q.audioTracks.flatMap(\.clips).first { q.mediaItem($0.mediaID)?.kind == .audio }!
            XCTAssertEqual(song.start, fr(30))
            XCTAssertEqual(song.fadeIn, fr(15))
        }
    }

    /// A reversed clip, at normal and double speed, comes back reversed from each format that can say so: the same
    /// part of its file, at the same speed.
    func testReversedClipsComeBackReversed() throws {
        for speed in [1.0, 2.0] {
            var p = sample().project
            // Beach (V1's first clip) and its sound, backwards.
            for t in [0, 3] {
                p.tracks[t].clips[0].reversed = true
                p.tracks[t].clips[0].speed = speed
            }
            if speed != 1 { for t in [0, 3] { p.tracks[t].clips[0].duration = fr(75) } }
            XCTAssertEqual(p.problems(), [])
            let original = p.tracks[0].clips[0]
            for format in ExchangeFormat.allCases {
                let back = try reimport(ExchangeExporter.export(p, format: format))
                XCTAssertFalse(back.warnings.contains { $0.contains("backwards") }, "\(format)")
                let clip = try XCTUnwrap(back.project.videoTracks[0].clips.first { $0.start == .zero }, "\(format)")
                XCTAssertTrue(clip.reversed, "\(format) at \(speed)")
                XCTAssertEqual(clip.speed, speed, accuracy: 0.001, "\(format)")
                XCTAssertEqual(clip.sourceStart, original.sourceStart, "\(format) at \(speed)")
                XCTAssertEqual(clip.duration, original.duration, "\(format)")
                if format != .fcpxml {
                    // Its sound is a clip of its own there, backwards too.
                    let sound = back.project.audioTracks.flatMap(\.clips).first { $0.start == .zero && $0.mediaID == clip.mediaID }
                    XCTAssertEqual(sound?.reversed, true, "\(format)")
                }
                XCTAssertEqual(back.project.problems(), [])
            }
        }
    }

    func testXMEMLLinksSpeedAndTransitionEdges() throws {
        let out = ExchangeExporter.export(sample().project, format: .xmeml).text
        let root = try XMLTree.parse(Data(out.utf8))
        var items: [XMLNode] = []
        root.all("clipitem", into: &items)
        // Every picture and its sound list both of them.
        let beach = items.filter { $0.value("name") == "Beach" }
        XCTAssertEqual(beach.count, 4)
        for item in beach { XCTAssertEqual(item.children("link").count, 2) }
        let refs = Set(beach[0].children("link").compactMap { $0.value("linkclipref") })
        XCTAssertTrue(refs.contains(beach[0]["id"]!))
        // A transition's sides are -1, the transition holds the cut.
        let city = items.first { $0.value("name") == "City.mov" }!
        XCTAssertEqual(city.value("start"), "-1")
        XCTAssertEqual(city.value("end"), "240")
        XCTAssertEqual(city.value("in"), "300")
        XCTAssertEqual(beach[0].value("end"), "-1")
        var transitions: [XMLNode] = []
        root.all("transitionitem", into: &transitions)
        let dissolve = transitions.first { $0.value("alignment") == "center" }!
        XCTAssertEqual(dissolve.value("start"), "135")
        XCTAssertEqual(dissolve.value("end"), "165")
        // Double speed: in and out in the file's frames, the speed in a Time Remap filter.
        let fast = beach.first { $0.value("start") == "300" }!
        XCTAssertEqual(fast.value("in"), "600")
        XCTAssertEqual(fast.value("out"), "720")
        XCTAssertTrue(out.contains("<effectid>timeremap</effectid>"))
        XCTAssertTrue(out.contains("<value>200</value>"))
    }

    func testXMEMLFadesBesideTouchingClips() throws {
        var sample = sample()
        // City ends with a fade to black right where the next clip starts: no transition into that clip.
        sample.project.tracks[0].clips[1].fadeOut = fr(10)
        sample.project.tracks[3].clips[1].fadeOut = fr(10)
        sample.project.tracks[0].clips[2].start = fr(240)
        sample.project.tracks[3].clips[2].start = fr(240)
        let back = try reimport(ExchangeExporter.export(sample.project, format: .xmeml))
        let p = back.project
        let city = p.videoTracks[0].clips.first { p.mediaItem($0.mediaID)?.name == "City.mov" }!
        XCTAssertEqual(city.fadeOut, fr(10))
        let after = p.videoTracks[0].clips.first { $0.start == fr(240) }!
        XCTAssertNil(after.transitionIn)
        XCTAssertEqual(after.fadeIn, .zero)
    }

    func testXMEMLNestedSequence() throws {
        var sample = sample()
        let ids = sample.project.tracks[0].clips.prefix(2).map(\.id)
        try sample.project.nest(clipIDs: ids, name: "Opening")
        let out = ExchangeExporter.export(sample.project, format: .xmeml).text
        let root = try XMLTree.parse(Data(out.utf8))
        var sequences: [XMLNode] = []
        root.all("sequence", into: &sequences)
        let nested = sequences.filter { $0.value("name") == "Opening" }
        XCTAssertEqual(nested.count, 1)
        // The compound clip's sound refers to the same sequence by id.
        let id = nested[0]["id"]!
        XCTAssertEqual(sequences.filter { $0["id"] == id }.count, 2)
        XCTAssertNotNil(nested[0].path(["media", "video", "track", "clipitem"]))
        // Read back: a compound clip (picture and its sound) of one sequence holding the same clips.
        let back = try reimport(ExchangeExporter.export(sample.project, format: .xmeml))
        XCTAssertEqual(back.warnings, [])
        let q = back.project
        XCTAssertEqual(q.problems(), [])
        XCTAssertEqual(q.nested.count, 1)
        XCTAssertEqual(q.nested.first?.name, "Opening")
        let compounds = q.tracks.flatMap(\.clips).filter { q.isCompoundClip($0) }
        XCTAssertEqual(compounds.count, 2)
        XCTAssertEqual(Set(compounds.map(\.mediaID)).count, 1)
        let original = sample.project.focused(on: sample.project.nested[0].id)!
        let inside = try XCTUnwrap(q.focused(on: compounds[0].mediaID))
        XCTAssertEqual(clips(inside, .video), clips(original, .video))
        XCTAssertEqual(clips(inside, .audio), clips(original, .audio))
        XCTAssertEqual(clips(q, .video), clips(sample.project, .video))
    }

    // MARK: EDL

    func testEDLRoundTrip() throws {
        let sample = sample()
        let out = ExchangeExporter.export(sample.project, format: .edl)
        XCTAssertEqual(out.fileName, "Trip & -Friends-.edl")
        let text = out.text
        XCTAssertTrue(text.hasPrefix("TITLE: Trip & <Friends>\nFCM: DROP FRAME\n"))
        XCTAssertTrue(text.contains("001  BEACH    V     C        00:00:01;00 00:00:05;15 01:00:00;00 01:00:04;15"))
        XCTAssertTrue(text.contains("* SOURCE FILE: Beach.mov"))
        XCTAssertTrue(text.contains("D    030"))
        XCTAssertTrue(text.contains("M2   BEACH    060.0"))
        XCTAssertTrue(text.contains("* LOC: 01:00:01;15 BLUE    Wave"))
        XCTAssertTrue(out.warnings.contains { $0.contains("first video track") && $0.contains("logo") && $0.contains("Hello world") })

        let back = try reimport(out, rate: .ntsc30)
        XCTAssertEqual(back.format, .edl)
        let p = back.project
        let main = p.videoTracks[0].clips.map { c in "\(p.mediaItem(c.mediaID)!.name) \(c.start.flicks / fr(1).flicks)+\(c.duration.flicks / fr(1).flicks) @\(c.sourceStart.flicks / fr(1).flicks) x\(c.speed)" }
        XCTAssertEqual(main, ["Beach 0+150 @30 x1.0", "City.mov 150+90 @300 x1.0", "Beach 300+60 @600 x2.0"])
        XCTAssertEqual(p.videoTracks[0].clips[1].transitionIn?.duration, fr(30))
        let song = p.audioTracks.flatMap(\.clips).first { p.mediaItem($0.mediaID)?.name == "song" }!
        XCTAssertEqual(song.start, fr(30))
        XCTAssertEqual(song.fadeIn, fr(15))
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).count, 4)
    }

    func testEDLFadeOutAndNonDropFrame() throws {
        var sample = sample(rate: .fps25)
        sample.project.tracks[0].clips[2].fadeOut = fr(10, .fps25)
        sample.project.tracks[3].clips[2].fadeOut = fr(10, .fps25)
        let out = ExchangeExporter.export(sample.project, format: .edl)
        XCTAssertTrue(out.text.contains("FCM: NON-DROP FRAME"))
        XCTAssertTrue(out.text.contains("BL       V     D    010 00:00:00:00 00:00:00:10 01:00:14:00 01:00:14:10"))
        let back = try reimport(out, rate: .fps25)
        let last = back.project.videoTracks[0].clips.last!
        XCTAssertEqual(last.end, fr(360, .fps25))
        XCTAssertEqual(last.fadeOut, fr(10, .fps25))
    }

    func testDropFrameTimecodes() {
        func tc(_ n: Int64) -> String { EDLExporter.timecode(n, perSecond: 30, drop: true) }
        XCTAssertEqual(tc(0), "00:00:00;00")
        XCTAssertEqual(tc(1799), "00:00:59;29")
        XCTAssertEqual(tc(1800), "00:01:00;02")
        XCTAssertEqual(tc(17982), "00:10:00;00")
        XCTAssertEqual(tc(107892), "01:00:00;00")
        // The importer reads them back to the same frames.
        for n: Int64 in [0, 1, 1799, 1800, 1801, 3597, 3598, 17981, 17982, 107892, 123456] {
            XCTAssertEqual(EDLImporter.frames(Substring(tc(n)), perSecond: 30, drop: true), n, tc(n))
        }
        XCTAssertEqual(EDLExporter.timecode(3600 * 25 + 26, perSecond: 25, drop: false), "01:00:01:01")
        XCTAssertEqual(EDLExporter.timecode(215784, perSecond: 60, drop: true), "01:00:00;00")
    }

    // MARK: Warnings, names, packages

    func testWarningsListWhatIsNotInTheFile() {
        var p = sample().project
        p.tracks[0].clips[0].color.exposure = 1
        p.tracks[0].clips[0].keyframes.scale = [Keyframe(time: fr(30), value: 1), Keyframe(time: fr(60), value: 2)]
        p.tracks[0].clips[1].keyframes.opacity = [Keyframe(time: fr(300), value: 1, easing: .easeIn), Keyframe(time: fr(330), value: 0)]
        p.tracks[0].clips[1].transitionIn?.kind = .spin
        p.tracks[4].clips[0].keyframes.volume = [Keyframe(time: .zero, value: 1), Keyframe(time: fr(60), value: 0.5)]
        let adjustment = MediaItem(name: "Look", kind: .adjustment, fileName: "", duration: .zero)
        p.media.append(adjustment)
        p.tracks[1].clips.append(Clip(mediaID: adjustment.id, start: fr(200), duration: fr(30)))
        for format in ExchangeFormat.allCases {
            let out = ExchangeExporter.export(p, format: format)
            let all = out.warnings.joined(separator: "\n")
            XCTAssertTrue(all.contains(format == .edl ? "\u{201C}Look\u{201D}" : "Adjustment layers aren't in the file (\u{201C}Look\u{201D})"), "\(format)")
            if format != .edl {
                XCTAssertTrue(all.contains("Colour adjustments aren't in the file (\u{201C}Beach\u{201D})"), "\(format)")
                XCTAssertTrue(all.contains("Changes over time to size"), "\(format)")
                XCTAssertTrue(all.contains("Keyframe curves are written as straight lines"), "\(format)")
                XCTAssertTrue(all.contains("cross dissolves"), "\(format)")
            }
        }
        // Opacity and volume keyframes are written.
        let fcp = ExchangeExporter.export(p, format: .fcpxml).text
        XCTAssertTrue(fcp.contains("<keyframe time=\"300300/30000s\" value=\"1\" interp=\"linear\"/>"))
        XCTAssertTrue(fcp.contains("value=\"-6.0206dB\""))
        let premiere = ExchangeExporter.export(p, format: .xmeml).text
        XCTAssertTrue(premiere.contains("<when>330</when>"))
    }

    func testMediaNamesAreUniqueAndSafe() {
        var p = Project(name: "a/b:c")
        let one = MediaItem(name: "Clip", kind: .video, fileName: "x1.mov", duration: s(5), hasAudio: false)
        let two = MediaItem(name: "Clip.MOV", kind: .video, fileName: "x2.mov", duration: s(5), hasAudio: false)
        let three = MediaItem(name: "../../etc/passwd", kind: .video, fileName: "x3.mp4", duration: s(5), hasAudio: false)
        let unlinked = MediaItem(name: "Gone", kind: .video, fileName: "", duration: s(5), hasAudio: false)
        p.media = [one, two, three, unlinked]
        p.tracks[0].clips = [Clip(mediaID: one.id, start: .zero, duration: s(1)), Clip(mediaID: two.id, start: s(1), duration: s(1)),
                             Clip(mediaID: three.id, start: s(2), duration: s(1)), Clip(mediaID: unlinked.id, start: s(3), duration: s(1))]
        let out = ExchangeExporter.export(p, format: .fcpxml)
        XCTAssertEqual(out.fileName, "a-b-c.fcpxml")
        XCTAssertEqual(out.media.map(\.exportedName), ["Clip.mov", "Clip 2.mov", "-..-etc-passwd.mp4", "Gone"])
        XCTAssertTrue(out.media.allSatisfy { ZipPath.isSafe("P/Media/" + $0.exportedName) })
        XCTAssertTrue(out.warnings.contains { $0.contains("isn't linked") })
    }

    func testPackageHoldsTheFileAndMedia() throws {
        let sample = sample()
        let out = ExchangeExporter.export(sample.project, format: .fcpxml)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("exchange-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [UUID: URL] = [:]
        for item in [sample.beach, sample.city, sample.song] {
            let url = folder.appendingPathComponent(item.fileName)
            try Data(item.name.utf8).write(to: url)
            files[item.id] = url
        }
        let zip = folder.appendingPathComponent("out.zip")
        try ExchangePackage.writeZip(out, files: files, to: zip)
        let reader = try ZipReader(url: zip)
        XCTAssertEqual(Set(reader.entries.map(\.path)), ["Trip & -Friends-/Trip & -Friends-.fcpxml", "Trip & -Friends-/Media/Beach.mov",
                                                         "Trip & -Friends-/Media/City.mov", "Trip & -Friends-/Media/song.m4a"])
        let xml = try reader.data(reader.entry("Trip & -Friends-/Trip & -Friends-.fcpxml")!)
        XCTAssertEqual(xml, out.data)
        XCTAssertEqual(try reader.data(reader.entry("Trip & -Friends-/Media/City.mov")!), Data("City.mov".utf8))

        let made = try ExchangePackage.writeFolder(out, files: files, in: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: made.appendingPathComponent("Media/song.m4a").path))
    }

    func testEmptyProjectAndEscaping() throws {
        var p = Project(name: "Empty \"quoted\" & co")
        p.markers = [Marker(time: s(2), name: "A <b> & \"c\"")]
        for format in ExchangeFormat.allCases {
            let out = ExchangeExporter.export(p, format: format)
            if format != .edl { XCTAssertNoThrow(try XMLTree.parse(out.data), "\(format)") }
        }
        let back = try reimport(ExchangeExporter.export(p, format: .fcpxml))
        XCTAssertEqual(back.project.markers.first?.name, "A <b> & \"c\"")
    }
}
