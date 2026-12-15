import XCTest
@testable import EditorCore

final class RenderCacheTests: XCTestCase {
    private let settings = RenderCacheSettings(width: 960, height: 540, salt: "test")

    /// V1: a 20 s video at 0–20 s with background removal (heavy). V2: a plain 4 s video at 30–34 s. An audio
    /// clip under all of it. Long enough that the first clip is cut into four 5 s units.
    private func makeProject() throws -> (Project, heavy: UUID, plain: UUID) {
        var p = Project(name: "Render", settings: ProjectSettings(width: 1920, height: 1080, frameRate: .fps30))
        let video = MediaItem(name: "A", kind: .video, fileName: "a.mov", duration: s(60), width: 1920, height: 1080,
                              frameRate: .fps30)
        let other = MediaItem(name: "B", kind: .video, fileName: "b.mov", duration: s(60), width: 1920, height: 1080,
                              frameRate: .fps30)
        let sound = MediaItem(name: "Music", kind: .audio, fileName: "m.m4a", duration: s(60), hasAudio: true)
        p.media = [video, other, sound]
        let v1 = p.videoTracks[0].id, a1 = p.audioTracks[0].id
        let heavy = try p.insert(media: video.id, inTrack: v1, at: .zero)
        try p.trimEnd(heavy.id, to: s(20))
        _ = try p.addEffect(.removeBackground, to: heavy.id)
        let plain = try p.insert(media: other.id, inTrack: v1, at: s(30))
        try p.trimEnd(plain.id, to: s(34))
        let music = try p.insert(media: sound.id, inTrack: a1, at: .zero)
        try p.trimEnd(music.id, to: s(34))
        XCTAssertEqual(p.problems(), [])
        return (p, heavy.id, plain.id)
    }

    private func units(_ p: Project, _ settings: RenderCacheSettings? = nil) -> [RenderUnit] {
        RenderCachePlan.units(p, settings: settings ?? self.settings)
    }

    private func hash(_ p: Project, at time: Time, _ settings: RenderCacheSettings? = nil) -> String? {
        units(p, settings).first { $0.range.contains(time) }?.hash
    }

    /// Hashes of the units in a stretch, keyed by their place.
    private func hashes(_ p: Project, in range: TimeRange) -> [TimeRange: String] {
        Dictionary(uniqueKeysWithValues: units(p).filter { $0.range.overlaps(range) }.map { ($0.range, $0.hash) })
    }

    // MARK: SHA-256

    func testSHA256KnownAnswers() {
        XCTAssertEqual(SHA256Digest.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Digest.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Digest.hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        // Over one block, with the length spilling into a second.
        XCTAssertEqual(SHA256Digest.hex(Data(repeating: 0x61, count: 1000)),
                       "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    // MARK: Units

    func testUnitsCoverTheTimelineOnFrames() throws {
        let (p, _, _) = try makeProject()
        let list = units(p)
        XCTAssertEqual(list.first?.range.start, .zero)
        XCTAssertEqual(list.last?.range.end, p.duration)
        for (a, b) in zip(list, list.dropFirst()) { XCTAssertEqual(a.range.end, b.range.start) }
        let frame = p.settings.frameRate.frame.flicks
        for unit in list {
            XCTAssertGreaterThan(unit.range.duration, .zero)
            if !unit.isEmpty { XCTAssertLessThanOrEqual(unit.range.duration, settings.maxUnitDuration) }
            XCTAssertEqual(unit.range.start.flicks % frame, 0)
            XCTAssertEqual(unit.hash.count, 64)
        }
        // 0–20 in four units of 5 s, the gap 20–30 as one, the plain clip 30–34 as one.
        XCTAssertEqual(list.map(\.range), [
            TimeRange(start: s(0), end: s(5)), TimeRange(start: s(5), end: s(10)), TimeRange(start: s(10), end: s(15)),
            TimeRange(start: s(15), end: s(20)), TimeRange(start: s(20), end: s(30)), TimeRange(start: s(30), end: s(34)),
        ])
        XCTAssertTrue(list[4].isEmpty)
        // Only some hashed: the same units, the others nameless.
        let some = RenderCachePlan.units(p, settings: settings) { $0.start == s(5) }
        XCTAssertEqual(some.map(\.range), list.map(\.range))
        XCTAssertEqual(some.map(\.hash), list.map { $0.range.start == s(5) ? $0.hash : "" })
        XCTAssertFalse(list[0].isEmpty)
        // The same picture in each 5 s piece of the clip is still a different stretch of the media.
        XCTAssertEqual(Set(list.prefix(4).map(\.hash)).count, 4)
    }

    func testNTSCUnitsStayOnFrames() throws {
        var (p, _, _) = try makeProject()
        p.settings.frameRate = FrameRate(30000, 1001)
        let frame = p.settings.frameRate.frame.flicks
        // Whole seconds aren't on this rate's frames, so segments end between frames; the cuts made inside a
        // segment are a whole number of frames from its start.
        let step = settings.maxUnitDuration.flicks / frame * frame
        let list = units(p)
        XCTAssertEqual(list.filter { $0.range.duration.flicks == step }.count, 4)
        for unit in list where !unit.isEmpty { XCTAssertLessThanOrEqual(unit.range.duration.flicks, step) }
        // Short units still work.
        let one = RenderCacheSettings(width: 960, height: 540, maxUnitDuration: Time(flicks: 1))
        let tiny = units(p, one)
        XCTAssertEqual(tiny.first?.range.duration, p.settings.frameRate.frame)
    }

    func testHashIsStableAndIgnoresIdentity() throws {
        let (p, _, _) = try makeProject()
        XCTAssertEqual(units(p), units(p))
        // The same edit list made again: new ids everywhere, the same picture.
        let (q, _, _) = try makeProject()
        XCTAssertNotEqual(p.id, q.id)
        let a = units(p), b = units(q)
        // Media ids are new too, so compare with those set alike.
        var r = q
        r.media = p.media
        for t in r.tracks.indices {
            for c in r.tracks[t].clips.indices {
                r.tracks[t].clips[c].mediaID = p.tracks[t].clips[c].mediaID
            }
        }
        XCTAssertEqual(units(r).map(\.hash), a.map(\.hash))
        XCTAssertNotEqual(b.map(\.hash), a.map(\.hash))
    }

    // MARK: Edits that change the picture change the hash

    func testEditsToTheUnitChangeItsHash() throws {
        let (base, heavy, _) = try makeProject()
        let at = s(7)
        let before = try XCTUnwrap(hash(base, at: at))
        let effectID = try XCTUnwrap(base.clip(heavy)?.effects.first?.id)
        let media = base.media

        let edits: [(String, (inout Project) throws -> Void)] = [
            ("effect added", { _ = try $0.addEffect(.gaussianBlur, to: heavy) }),
            ("effect setting", { try $0.setEffectParameter("feather", of: effectID, in: heavy, to: 0.9, at: nil) }),
            ("effect off", { try $0.setEffectEnabled(effectID, in: heavy, false) }),
            ("effect removed", { try $0.removeEffect(effectID, from: heavy) }),
            ("exposure", { $0.set(heavy) { $0.color.exposure = 0.5 } }),
            ("look", { $0.set(heavy) { $0.color.lut = LUTReference(id: "builtin.teal", name: "Teal") } }),
            ("mask", { _ = try $0.addMask(.ellipse, to: heavy) }),
            ("scale", { $0.set(heavy) { $0.transform.scale = 1.2 } }),
            ("position", { $0.set(heavy) { $0.transform.x = 0.1 } }),
            ("fit", { $0.set(heavy) { $0.transform.fit = .fill } }),
            ("opacity", { $0.set(heavy) { $0.opacity = 0.5 } }),
            ("blend", { $0.set(heavy) { $0.blendMode = .screen } }),
            ("stabilised", { $0.set(heavy) {
                $0.stabilization = Stabilization(analysisID: UUID(), clipID: heavy, sourceRange: TimeRange(start: .zero, end: s(20)))
            } }),
            ("slip", { $0.set(heavy) { $0.sourceStart = s(1) } }),
            ("speed", { _ = try $0.setSpeed(heavy, 0.5) }),
            ("reversed", { $0.set(heavy) { $0.reversed = true } }),
            ("freeze", { $0.set(heavy) { $0.freeze = true } }),
            ("other media", { $0.set(heavy) { $0.mediaID = media[1].id } }),
            ("media file replaced", { $0.media[0].fileName = "optimised.mov" }),
            ("media size", { $0.media[0].width = 3840; $0.media[0].height = 2160 }),
            ("track hidden", { $0.tracks[0].hidden = true }),
            ("layer above", {
                let v2 = $0.addTrack(.video)
                _ = try $0.insert(media: media[1].id, inTrack: v2, at: s(6))
            }),
            ("project size", { $0.settings.width = 1280; $0.settings.height = 720 }),
            ("frame rate", { $0.settings.frameRate = .fps25 }),
            ("fade in reaching it", { $0.set(heavy) { $0.fadeIn = s(8) } }),
        ]
        for (name, edit) in edits {
            var p = base
            try edit(&p)
            XCTAssertNotEqual(hash(p, at: at), before, name)
        }
    }

    func testKeyframesNearTheUnitChangeItAndFarOnesDont() throws {
        var (p, heavy, _) = try makeProject()
        // Animate the scale with keyframes at 1, 12 and 18 s (media time is timeline time here).
        p.set(heavy) {
            $0.keyframes.scale = [Keyframe(time: s(1), value: 1), Keyframe(time: s(12), value: 2), Keyframe(time: s(18), value: 1)]
        }
        let unit = TimeRange(start: s(5), end: s(10))
        let before = try XCTUnwrap(hash(p, at: s(7)))
        XCTAssertEqual(units(p).first { $0.range.contains(s(7)) }?.range, unit)

        var q = p
        // The keyframe after the unit shapes it: changing it changes the unit.
        q.set(heavy) { $0.keyframes.scale[1].value = 3 }
        XCTAssertNotEqual(hash(q, at: s(7)), before)
        // Moving the one before it too.
        q = p
        q.set(heavy) { $0.keyframes.scale[0].time = s(2) }
        XCTAssertNotEqual(hash(q, at: s(7)), before)
        // The one after next doesn't.
        q = p
        q.set(heavy) { $0.keyframes.scale[2].value = 5 }
        XCTAssertEqual(hash(q, at: s(7)), before)
        // A new one inside does.
        q = p
        q.set(heavy) { $0.keyframes.scale.insert(Keyframe(time: s(8), value: 1.5), at: 1) }
        XCTAssertNotEqual(hash(q, at: s(7)), before)
        // A new one far before the first that counts doesn't.
        q = p
        q.set(heavy) { $0.keyframes.scale.insert(Keyframe(time: s(0.5), value: 9), at: 0) }
        XCTAssertEqual(hash(q, at: s(7)), before)
        // One just past the unit's end, within the shutter margin, does.
        q = p
        q.set(heavy) { $0.keyframes.scale.insert(Keyframe(time: s(10) + Time(flicks: 1000), value: 1.7), at: 1) }
        XCTAssertNotEqual(hash(q, at: s(7)), before)

        // The same for an effect's own animation.
        let effectID = try XCTUnwrap(p.clip(heavy)?.effects.first?.id)
        q = p
        q.set(heavy) {
            $0.effects[0].parameters["feather"] = Animatable(value: 0.2, keyframes: [Keyframe(time: s(15), value: 0.1),
                                                                                   Keyframe(time: s(19), value: 0.8)])
        }
        let animated = try XCTUnwrap(hash(q, at: s(7)))
        XCTAssertNotEqual(animated, before)   // the first keyframe after the unit holds its value over it
        var r = q
        try r.setEffectParameter("feather", of: effectID, in: heavy, to: 0.9, at: s(19))
        XCTAssertEqual(hash(r, at: s(7)), animated)
        XCTAssertNotEqual(hash(r, at: s(17)), hash(q, at: s(17)))

        // Volume keyframes never count.
        q = p
        q.set(heavy) { $0.keyframes.volume = [Keyframe(time: s(7), value: 0)] }
        XCTAssertEqual(hash(q, at: s(7)), before)
    }

    func testTransitionsAndTitlesChangeTheirUnits() throws {
        var (p, heavy, plain) = try makeProject()
        try p.move(plain, toTrack: p.videoTracks[0].id, start: s(20))
        let before = units(p)
        try p.setTransition(plain, Transition(kind: .crossDissolve, duration: s(1)))
        let after = units(p)
        // The units over the transition change; those well away from it don't.
        let mid = try XCTUnwrap(after.first { $0.range.contains(s(20)) })
        XCTAssertFalse(before.contains { $0.hash == mid.hash })
        XCTAssertEqual(hash(p, at: s(2)), before.first { $0.range.contains(s(2)) }?.hash)
        var q = p
        try q.setTransition(plain, Transition(kind: .dipToBlack, duration: s(1)))
        XCTAssertNotEqual(hash(q, at: s(20)), mid.hash)
        _ = heavy

        // A title's words.
        var t = p
        let title = MediaItem(name: "Title", kind: .title, fileName: "", duration: .zero)
        t.media.append(title)
        let v2 = t.addTrack(.video)
        let placed = try t.insert(media: title.id, inTrack: v2, at: s(1))
        t.set(placed.id) { $0.title = TitleContent(text: "Hello") }
        let titled = try XCTUnwrap(hash(t, at: s(2)))
        t.set(placed.id) { $0.title?.text = "Hello there" }
        XCTAssertNotEqual(hash(t, at: s(2)), titled)
    }

    func testOutputSettingsChangeEveryHash() throws {
        let (p, _, _) = try makeProject()
        let a = units(p).map(\.hash)
        for other in [RenderCacheSettings(width: 1280, height: 720, salt: "test"),
                      RenderCacheSettings(width: 960, height: 540, salt: "build 2")] {
            let b = units(p, other).map(\.hash)
            XCTAssertEqual(a.count, b.count)
            for (x, y) in zip(a, b) { XCTAssertNotEqual(x, y) }
        }
    }

    // MARK: Edits that don't change the picture keep the hash

    func testUnrelatedEditsKeepTheHash() throws {
        let (base, heavy, plain) = try makeProject()
        let watched = TimeRange(start: .zero, end: s(20))
        let before = hashes(base, in: watched)
        XCTAssertEqual(before.count, 4)
        let effectID = try XCTUnwrap(base.clip(heavy)?.effects.first?.id)
        let music = try XCTUnwrap(base.audioTracks.first?.clips.first?.id)

        let edits: [(String, (inout Project) throws -> Void)] = [
            ("volume", { $0.set(heavy) { $0.volume = 0.2 } }),
            ("muted", { $0.set(heavy) { $0.muted = true } }),
            ("audio effect", { $0.set(heavy) { $0.audioEffects = [AudioEffect(kind: .reverb)] } }),
            ("music trimmed", { try $0.trimEnd(music, to: s(25)) }),
            ("music muted", { $0.set(music) { $0.volume = 0 } }),
            ("audio track", { _ = $0.addTrack(.audio) }),
            ("marker", { _ = $0.addMarker(at: s(3), name: "Look") }),
            ("project name", { $0.name = "Renamed" }),
            ("media name", { $0.media[0].name = "Renamed" }),
            ("other clip's colour", { $0.set(plain) { $0.color.exposure = 1 } }),
            ("other clip moved", { try $0.move(plain, toTrack: $0.videoTracks[0].id, start: s(40)) }),
            ("in and out marks", { $0.setInPoint(s(2)); $0.setOutPoint(s(9)) }),
            ("linked", { $0.set(heavy) { $0.linkID = UUID() } }),
            ("new clip id", { $0.set(heavy) { $0.id = UUID() } }),
            ("empty video track above", { _ = $0.addTrack(.video) }),
            ("an unused effect setting", { try $0.setEffectEnabled(effectID, in: heavy, true) }),
        ]
        for (name, edit) in edits {
            var p = base
            try edit(&p)
            XCTAssertEqual(hashes(p, in: watched), before, name)
        }
    }

    func testCutsAndTrimsElsewhereInTheClipKeepItsOtherUnits() throws {
        let (base, heavy, _) = try makeProject()
        let first = try XCTUnwrap(hash(base, at: s(1)))
        let second = try XCTUnwrap(hash(base, at: s(6)))

        // A razor cut at 12 s: the units before it are the same stretch of the same picture.
        var cut = base
        _ = try cut.split(heavy, at: s(12))
        XCTAssertEqual(hash(cut, at: s(1)), first)
        XCTAssertEqual(hash(cut, at: s(6)), second)
        XCTAssertNotEqual(hash(cut, at: s(11)), hash(base, at: s(11)))   // now 10–12, a shorter unit

        // Trimming the far end.
        var trimmed = base
        _ = try trimmed.trimEnd(heavy, to: s(16))
        XCTAssertEqual(hash(trimmed, at: s(1)), first)
        XCTAssertEqual(hash(trimmed, at: s(6)), second)

        // But not with a fade out, which is timed from the clip's end... unless the fade still ends the same way:
        // the clip's end is then part of every unit.
        var faded = base
        faded.set(heavy) { $0.fadeOut = s(1) }
        let fadedFirst = try XCTUnwrap(hash(faded, at: s(1)))
        XCTAssertNotEqual(fadedFirst, first)
        _ = try faded.trimEnd(heavy, to: s(16))
        XCTAssertNotEqual(hash(faded, at: s(1)), fadedFirst)
    }

    func testMovedContentKeepsItsHash() throws {
        let (base, heavy, plain) = try makeProject()
        let old = units(base).filter { $0.range.end <= s(20) }.map(\.hash)
        // The whole clip moved later by whole frames: the same units, at their new place.
        var moved = base
        try moved.move(heavy, toTrack: moved.videoTracks[0].id, start: s(40) + moved.settings.frameRate.frame)
        let new = units(moved).filter { $0.range.start >= s(40) && $0.range.end <= s(61) }.map(\.hash)
        XCTAssertEqual(new, old)
        // Off the frame grid, frames fall elsewhere in the media: new hashes.
        var off = base
        // (Edits keep clips on frames, so this is set by hand: a project whose frame rate changed can have it.)
        try off.move(heavy, toTrack: off.videoTracks[0].id, start: s(40))
        off.set(heavy) { $0.start = s(40) + Time(flicks: 1001) }
        let offHashes = units(off).filter { $0.range.start >= s(40) && $0.range.end <= s(61) }.map(\.hash)
        XCTAssertEqual(offHashes.count, old.count)
        XCTAssertTrue(Set(offHashes).isDisjoint(with: old))
        _ = plain
    }

    func testTransitionUnitsAreTiedToTheirPlace() throws {
        var (p, heavy, plain) = try makeProject()
        try p.move(plain, toTrack: p.videoTracks[0].id, start: s(20))
        try p.setTransition(plain, Transition(kind: .crossDissolve, duration: s(1)))
        let at = try XCTUnwrap(hash(p, at: s(20)))
        // Both clips moved later together by a second: the transition plays the same, but at another time.
        var q = p
        try q.move(plain, toTrack: q.videoTracks[0].id, start: s(31))
        try q.move(heavy, toTrack: q.videoTracks[0].id, start: s(1))
        try q.setTransition(plain, nil)
        let moved = try q.insert(media: q.media[1].id, inTrack: q.videoTracks[0].id, at: s(21))
        _ = moved
        XCTAssertNotEqual(hash(q, at: s(21)), at)
    }

    // MARK: How heavy

    func testCostAndNeedsRender() throws {
        var (p, heavy, plain) = try makeProject()
        let list = units(p)
        XCTAssertTrue(try XCTUnwrap(list.first { $0.range.contains(s(1)) }).needsRender)
        let plainUnit = try XCTUnwrap(list.first { $0.range.contains(s(31)) })
        XCTAssertEqual(plainUnit.cost, 1)
        XCTAssertFalse(plainUnit.needsRender)
        let gap = try XCTUnwrap(list.first { $0.range.contains(s(25)) })
        XCTAssertEqual(gap.cost, 0)
        XCTAssertFalse(gap.needsRender)

        func needs(_ edit: (inout Clip) -> Void) throws -> Bool {
            var q = p
            q.set(plain, edit)
            return try XCTUnwrap(units(q).first { $0.range.contains(s(31)) }).needsRender
        }
        var blur = Effect(kind: .motionBlur)
        blur.parameters["quality"] = Animatable(value: 3)
        XCTAssertTrue(try needs { $0.effects = [blur] })
        blur.parameters["quality"] = Animatable(value: 1)
        XCTAssertFalse(try needs { $0.effects = [blur] })
        blur.parameters["quality"] = Animatable(value: 1, keyframes: [Keyframe(time: s(30), value: 3)])
        XCTAssertTrue(try needs { $0.effects = [blur] })
        XCTAssertFalse(try needs { $0.effects = [Effect(kind: .vignette)] })
        var off = Effect(kind: .removeBackground)
        off.enabled = false
        XCTAssertFalse(try needs { $0.effects = [off] })
        XCTAssertTrue(try needs {
            $0.stabilization = Stabilization(analysisID: UUID(), clipID: plain, sourceRange: TimeRange(start: .zero, end: s(4)))
        })
        XCTAssertTrue(try needs { $0.speed = 0.5; $0.slowMotionQuality = .opticalFlow })
        XCTAssertFalse(try needs { $0.speed = 0.5; $0.slowMotionQuality = .frameSampling })
        XCTAssertFalse(try needs { $0.speed = 2; $0.slowMotionQuality = .opticalFlow })

        // Many layers.
        for _ in 0..<3 {
            let track = p.addTrack(.video)
            _ = try p.insert(media: p.media[1].id, inTrack: track, at: s(30))
        }
        let stacked = try XCTUnwrap(units(p).first { $0.range.contains(s(31)) })
        XCTAssertEqual(stacked.cost, 4)
        XCTAssertTrue(stacked.needsRender)
        _ = heavy
    }

    // MARK: The bar

    func testStatusAndBar() throws {
        let (p, _, _) = try makeProject()
        let list = units(p)
        let barNone = RenderCachePlan.bar(list, rendered: [], rendering: [])
        XCTAssertEqual(barNone.map(\.status), [.unrendered, .none])
        XCTAssertEqual(barNone[0].range, TimeRange(start: .zero, end: s(20)))
        XCTAssertEqual(barNone[1].range, TimeRange(start: s(20), end: s(34)))

        let bar = RenderCachePlan.bar(list, rendered: [list[0].hash, list[1].hash], rendering: [list[2].hash])
        XCTAssertEqual(bar.map(\.status), [.rendered, .rendering, .unrendered, .none])
        XCTAssertEqual(bar.map(\.range.start), [s(0), s(10), s(15), s(20)])
        XCTAssertEqual(bar.last?.range.end, p.duration)
        // A light unit rendered anyway shows as rendered.
        XCTAssertEqual(list[5].status(rendered: [list[5].hash], rendering: []), .rendered)
        XCTAssertEqual(list[5].status(rendered: [], rendering: []), .none)
        XCTAssertTrue(RenderCachePlan.bar([], rendered: [], rendering: []).isEmpty)
    }

    // MARK: The queue

    func testQueueStartsAtThePlayheadAndLooksAhead() throws {
        var (p, heavy, _) = try makeProject()
        p.set(heavy) { $0.keyframes.x = [Keyframe(time: .zero, value: 0), Keyframe(time: s(20), value: 1)] }
        let list = units(p)
        let order = RenderCachePlan.queue(list, playhead: s(11), rendered: []).map(\.range.start)
        XCTAssertEqual(order, [s(10), s(15), s(5), s(0)])
        let done = RenderCachePlan.queue(list, playhead: s(11), rendered: [list[2].hash]).map(\.range.start)
        XCTAssertEqual(done, [s(15), s(5), s(0)])
        let inOut = RenderCachePlan.queue(list, playhead: .zero, rendered: [],
                                          within: TimeRange(start: s(6), end: s(12))).map(\.range.start)
        XCTAssertEqual(inOut, [s(5), s(10)])
        // "Render all": light units too, but never a gap.
        let all = RenderCachePlan.queue(list, playhead: .zero, rendered: [], all: true).map(\.range.start)
        XCTAssertEqual(all, [s(0), s(5), s(10), s(15), s(30)])
    }

    func testQueueRendersAHashOnce() throws {
        let (p, _, _) = try makeProject()
        var list = units(p)
        list[3].hash = list[0].hash
        let queue = RenderCachePlan.queue(list, playhead: .zero, rendered: [])
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(Set(queue.map(\.hash)).count, 3)
        XCTAssertEqual(RenderCachePlan.units(list, overlapping: TimeRange(start: s(4), end: s(6))).count, 2)
    }

    // MARK: Keeping it small

    func testEvictionsGoOldestFirstAndKeepTheOpenProject() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let files = [
            RenderFileInfo(id: "a", bytes: 400, lastUsed: now.addingTimeInterval(-300)),
            RenderFileInfo(id: "b", bytes: 300, lastUsed: now.addingTimeInterval(-100)),
            RenderFileInfo(id: "c", bytes: 300, lastUsed: now.addingTimeInterval(-200)),
            RenderFileInfo(id: "d", bytes: 200, lastUsed: now),
        ]
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 2000), [])
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 1200), [])
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 1000), ["a"])
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 600), ["a", "c"])
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 600, keep: ["a"]), ["c", "b"])
        XCTAssertEqual(RenderCachePlan.evictions(files, limit: 0, keep: ["d"]), ["a", "c", "b"])
        XCTAssertEqual(RenderCachePlan.evictions([], limit: 0), [])
    }

    func testFileSize() {
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 1920, projectHeight: 1080, scale: 0.5) == (960, 540))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 1920, projectHeight: 1080, scale: 1) == (1920, 1080))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 3840, projectHeight: 2160, scale: 1) == (1920, 1080))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 1080, projectHeight: 1920, scale: 0.25) == (270, 480))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 1001, projectHeight: 999, scale: 0.5) == (500, 500))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 40, projectHeight: 20, scale: 0.1) == (16, 16))
        XCTAssertTrue(RenderCacheSettings.fileSize(projectWidth: 1920, projectHeight: 1080, scale: .nan) == (1920, 1080))
    }
}

private extension Project {
    /// Changes any field of a clip, as the edits that `adjust` leaves to others do.
    mutating func set(_ id: UUID, _ change: (inout Clip) -> Void) {
        guard let at = locate(id) else { return }
        change(&tracks[at.track].clips[at.clip])
    }
}
