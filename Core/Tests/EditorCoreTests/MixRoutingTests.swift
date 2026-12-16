import XCTest
@testable import EditorCore

final class MixRoutingTests: XCTestCase {
    func testNoRoutingSavesNothingAndOldFilesOpen() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let plain = try ProjectFile.encode(p)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("\"mix\""))
        // Something set, then taken away again: the file is as before.
        let fx = try p.addMixEffect(.equalizer, to: .track(a1))
        XCTAssertTrue(String(decoding: try ProjectFile.encode(p), as: UTF8.self).contains("\"mix\""))
        try p.removeMixEffect(fx.id, from: .track(a1))
        XCTAssertNil(p.mixStore)
        XCTAssertEqual(try ProjectFile.encode(p), plain)
        // A file from before the routing (no "mix") opens with none.
        let reopened = try ProjectFile.decode(plain)
        XCTAssertTrue(reopened.mix.isEmpty)
        XCTAssertEqual(reopened.mixPaths(for: reopened.track(a1)!).count, 1)
    }

    func testRoutingRoundTripsAndToleratesMissingKeys() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        let bus = p.addSubmix(name: "Dialogue")
        let verb = p.addSubmix()
        XCTAssertEqual(verb.name, "Submix 2")
        try p.setTrackOutput(a1, to: bus.id)
        try p.addSend(from: v1, to: verb.id, level: 0.5, preFader: true)
        let comp = try p.addMixEffect(.compressor, to: .submix(bus.id))
        try p.addMixEffect(.limiter, to: .master)
        try p.setMixEffectKeyframing(true, parameter: "threshold", of: comp.id, in: .submix(bus.id), at: s(1))
        try p.setMixEffectParameter("threshold", of: comp.id, in: .submix(bus.id), to: -30, at: s(3))
        XCTAssertEqual(p.problems(), [])
        let reopened = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(reopened, p)

        // Entries written by a later app with only some keys still open.
        let id = UUID(), track = UUID()
        let json = """
        {"submixes": [{"id": "\(id.uuidString)"}], "tracks": [{"trackID": "\(track.uuidString)", "output": "\(id.uuidString)",
          "sends": [{"id": "\(UUID().uuidString)", "submix": "\(id.uuidString)"}]}]}
        """
        let routing = try JSONDecoder().decode(MixRouting.self, from: Data(json.utf8))
        XCTAssertEqual(routing.submixes.first?.volume, 1)
        XCTAssertEqual(routing.submixes.first?.name, "Submix")
        XCTAssertEqual(routing.tracks.first?.sends.first?.level, 1)
        XCTAssertEqual(routing.tracks.first?.sends.first?.preFader, false)
        XCTAssertEqual(routing.tracks.first?.effects, [])
        XCTAssertEqual(routing.masterEffects, [])
    }

    func testLoopsAreRefused() throws {
        var (p, _, _, _, _, _) = makeProject()
        let a = p.addSubmix(), b = p.addSubmix(), c = p.addSubmix()
        try p.setSubmixOutput(a.id, to: b.id)
        try p.setSubmixOutput(b.id, to: c.id)
        let before = p
        XCTAssertThrowsError(try p.setSubmixOutput(c.id, to: a.id)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertThrowsError(try p.setSubmixOutput(a.id, to: a.id))
        XCTAssertThrowsError(try p.setSubmixOutput(a.id, to: UUID())) { XCTAssertEqual($0 as? EditError, .noSuchTrack) }
        XCTAssertEqual(p, before)
        XCTAssertEqual(p.submixChain(from: a.id).map(\.id), [a.id, b.id, c.id])
        // Rerouting the end is fine.
        try p.setSubmixOutput(c.id, to: nil)
        XCTAssertEqual(p.problems(), [])

        // A loop in a file (never made by the edits) is reported, and playing it doesn't hang.
        var bad = p
        var routing = bad.mix
        routing.submixes[2].output = a.id
        bad.mix = routing
        XCTAssertTrue(bad.problems().contains { $0.contains("loop") })
        XCTAssertEqual(bad.submixChain(from: a.id).count, 3)
    }

    func testRemovingASubmixReroutesWhatWentIntoIt() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        let top = p.addSubmix(name: "Top"), mid = p.addSubmix(name: "Mid"), other = p.addSubmix(name: "Other")
        try p.setSubmixOutput(mid.id, to: top.id)
        try p.setSubmixOutput(other.id, to: mid.id)
        try p.setTrackOutput(a1, to: mid.id)
        try p.addSend(from: v1, to: mid.id)
        try p.removeSubmix(mid.id)
        XCTAssertEqual(p.trackMix(a1).output, top.id)
        XCTAssertEqual(p.submix(other.id)?.output, top.id)
        XCTAssertEqual(p.trackMix(v1).sends, [])
        XCTAssertNil(p.mix.track(v1), "an entry left with nothing is dropped")
        XCTAssertEqual(p.problems(), [])
        XCTAssertThrowsError(try p.removeSubmix(mid.id))
        XCTAssertThrowsError(try p.setTrackOutput(a1, to: mid.id))
        XCTAssertThrowsError(try p.addSend(from: a1, to: mid.id))
    }

    func testPathsStagesInOrder() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let bus = p.addSubmix(name: "Bus"), verb = p.addSubmix(name: "Verb")
        try p.setTrackOutput(a1, to: bus.id)
        try p.setTrackVolume(a1, to: 0.5)
        try p.setTrackPan(a1, to: 0.25)
        try p.setSubmixVolume(bus.id, to: 2)
        try p.setSubmixPan(bus.id, to: -0.5)
        try p.setMasterVolume(0.8)
        let eq = try p.addMixEffect(.equalizer, to: .track(a1))
        let off = try p.addMixEffect(.delay, to: .track(a1))
        try p.setMixEffectEnabled(off.id, in: .track(a1), false)
        let busFX = try p.addMixEffect(.compressor, to: .submix(bus.id))
        let masterFX = try p.addMixEffect(.limiter, to: .master)
        let post = try p.addSend(from: a1, to: verb.id, level: 0.25)
        let pre = try p.addSend(from: a1, to: verb.id, level: 2, preFader: true)

        let paths = p.mixPaths(for: p.track(a1)!)
        XCTAssertEqual(paths.map(\.send), [nil, post.id, pre.id])
        let main = paths[0]
        XCTAssertEqual(main.stages.map(\.role), [.strip(.track(a1)), .strip(.submix(bus.id)), .strip(.master)])
        XCTAssertEqual(main.stages.map { $0.effects.map(\.id) }, [[eq.id], [busFX.id], [masterFX.id]], "bypassed effects left out")
        XCTAssertEqual(main.stages.map(\.gain), [0.5, 2, 0.8])
        XCTAssertEqual(main.stages.map(\.pan), [0.25, -0.5, 0])
        XCTAssertEqual(main.gain, 0.8, accuracy: 1e-12)
        XCTAssertEqual(p.mixGain(of: p.track(a1)!), 0.8, accuracy: 1e-12)
        XCTAssertEqual(main.stages.map(\.metered), [true, true, true])

        // Post-fader: the fader and pan, then the level. Pre-fader: effects only, then the level.
        XCTAssertEqual(paths[1].stages.map(\.role), [.strip(.track(a1)), .send(post.id), .strip(.submix(verb.id)), .strip(.master)])
        XCTAssertEqual(paths[1].stages.map(\.gain), [0.5, 0.25, 1, 0.8])
        XCTAssertEqual(paths[1].stages[0].pan, 0.25)
        XCTAssertEqual(paths[2].stages.map(\.gain), [1, 2, 1, 0.8])
        XCTAssertEqual(paths[2].stages[0].pan, 0)
        XCTAssertEqual(paths[2].stages[0].effects.map(\.id), [eq.id])
        // The track's meter counts its own output only.
        XCTAssertEqual(paths[1].stages.map(\.metered), [false, false, true, true])
    }

    func testMuteAndSoloThroughSubmixes() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        let a2 = p.addTrack(.audio)
        let bus = p.addSubmix(), verb = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        try p.addSend(from: a2, to: verb.id)
        func heard(_ id: UUID) -> [UUID?] { p.mixPaths(for: p.track(id)!).map(\.send) }

        // A muted submix silences what goes into it, not the tracks' sends elsewhere.
        try p.setSubmixMuted(bus.id, true)
        XCTAssertFalse(p.isAudible(p.track(a1)!))
        XCTAssertEqual(p.mixGain(of: p.track(a1)!), 0)
        try p.setSubmixMuted(bus.id, false)
        try p.setSubmixMuted(verb.id, true)
        XCTAssertEqual(heard(a2).count, 1)
        try p.setSubmixMuted(verb.id, false)
        XCTAssertEqual(heard(a2).count, 2)

        // Soloing a submix: what goes into it is heard, the rest isn't.
        try p.setSubmixSolo(bus.id, true)
        XCTAssertTrue(p.hasSolo)
        XCTAssertTrue(p.isAudible(p.track(a1)!))
        XCTAssertFalse(p.isAudible(p.track(v1)!))
        XCTAssertEqual(heard(a2), [])
        // Soloing the reverb bus too brings in a2's send only.
        try p.setSubmixSolo(verb.id, true)
        XCTAssertEqual(heard(a2).count, 1)
        XCTAssertNotNil(heard(a2).first ?? nil)
        // Exclusive solo of a track clears the submixes' solos.
        try p.setTrackSolo(v1, true, exclusive: true)
        XCTAssertFalse(p.mix.submixes.contains(where: \.solo))
        XCTAssertTrue(p.isAudible(p.track(v1)!))
        XCTAssertFalse(p.isAudible(p.track(a1)!))
        // And the other way round.
        try p.setSubmixSolo(verb.id, true, exclusive: true)
        XCTAssertFalse(p.tracks.contains(where: \.solo))
        // A muted track isn't heard through its sends either.
        try p.setTrackMuted(a2, true)
        XCTAssertEqual(heard(a2), [])
        XCTAssertEqual(p.problems(), [])
    }

    func testStripEffectEditsAndKeyframes() throws {
        var (p, _, _, _, _, a1) = makeProject()
        p.settings.frameRate = .ntsc30
        let strip = MixStrip.track(a1)
        let a = try p.addMixEffect(.highPass, to: strip)
        let b = try p.addMixEffect(.reverb, to: strip)
        try p.moveMixEffect(b.id, in: strip, to: -5)
        XCTAssertEqual(p.mixEffects(strip).map(\.id), [b.id, a.id])
        try p.moveMixEffect(b.id, in: strip, to: 99)
        XCTAssertEqual(p.mixEffects(strip).map(\.id), [a.id, b.id])

        // Plain value, clamped.
        try p.setMixEffectParameter("frequency", of: a.id, in: strip, to: 99_999, at: nil)
        XCTAssertEqual(p.mixEffects(strip)[0].value("frequency", at: .zero), 2000)
        // Keyframes in timeline time, on frames.
        try p.setMixEffectKeyframing(true, parameter: "frequency", of: a.id, in: strip, at: s(2))
        XCTAssertThrowsError(try p.setMixEffectParameter("frequency", of: a.id, in: strip, to: 100, at: nil))
        try p.setMixEffectParameter("frequency", of: a.id, in: strip, to: 100, at: s(4))
        let keys = p.mixEffects(strip)[0].parameters["frequency"]!.keyframes
        XCTAssertEqual(keys.count, 2)
        XCTAssertTrue(keys.allSatisfy { p.settings.frameRate.snap($0.time) == $0.time })
        XCTAssertEqual(p.mixEffects(strip)[0].value("frequency", at: s(3)), 1050, accuracy: 5)
        XCTAssertTrue(p.hasMixKeyframe(parameter: "frequency", of: a.id, in: strip, at: s(4)))
        XCTAssertFalse(p.hasMixKeyframe(parameter: "frequency", of: a.id, in: strip, at: s(5)))
        try p.setMixEffectKeyframeEasing(.easeInOut, parameter: "frequency", of: a.id, in: strip, at: s(2))
        XCTAssertEqual(p.mixEffects(strip)[0].parameters["frequency"]!.keyframes[0].easing, .easeInOut)
        XCTAssertThrowsError(try p.setMixEffectParameter("frequency", of: a.id, in: strip, to: 100, at: s(-1)))
        // Removing keyframes: the last one leaves its value.
        try p.removeMixEffectKeyframe(parameter: "frequency", of: a.id, in: strip, at: s(2))
        try p.removeMixEffectKeyframe(parameter: "frequency", of: a.id, in: strip, at: s(4))
        XCTAssertFalse(p.mixEffects(strip)[0].parameters["frequency"]!.isAnimated)
        XCTAssertEqual(p.mixEffects(strip)[0].parameters["frequency"]!.value, 100)

        // Off keeps the value at that time.
        try p.setMixEffectKeyframing(true, parameter: "mix", of: b.id, in: strip, at: .zero)
        try p.setMixEffectParameter("mix", of: b.id, in: strip, to: 1, at: s(10))
        try p.setMixEffectKeyframing(false, parameter: "mix", of: b.id, in: strip, at: s(5))
        XCTAssertEqual(p.mixEffects(strip)[1].parameters["mix"]!.value, 0.65, accuracy: 0.01)

        // Bypass, unknown settings and effects, noise profiles.
        try p.setMixEffectEnabled(b.id, in: strip, false)
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!)[0].stages[0].effects.map(\.id), [a.id])
        let before = p
        XCTAssertThrowsError(try p.setMixEffectParameter("nope", of: a.id, in: strip, to: 1, at: nil))
        XCTAssertThrowsError(try p.setMixEffectParameter("frequency", of: a.id, in: strip, to: .nan, at: nil))
        XCTAssertThrowsError(try p.removeMixEffect(UUID(), from: strip)) { XCTAssertEqual($0 as? EditError, .noSuchEffect) }
        XCTAssertThrowsError(try p.addMixEffect(.equalizer, to: .track(UUID()))) { XCTAssertEqual($0 as? EditError, .noSuchTrack) }
        XCTAssertThrowsError(try p.addMixEffect(.equalizer, to: .submix(UUID())))
        XCTAssertThrowsError(try p.setMixNoiseProfile(nil, of: a.id, in: strip))
        XCTAssertEqual(p, before)
        let dn = try p.addMixEffect(.denoise, to: .master)
        let profile = NoiseProfile(sampleRate: 48_000, frameSize: 8, power: [1, 1, 1, 1, 1])
        try p.setMixNoiseProfile(profile, of: dn.id, in: .master)
        XCTAssertEqual(p.mixEffects(.master)[0].noiseProfile, profile)
        XCTAssertEqual(p.problems(), [])

        // Allowed on a locked track, like the faders.
        p.tracks[1].locked = true
        try p.addMixEffect(.deEss, to: strip)
    }

    func testSendEdits() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let verb = p.addSubmix()
        let send = try p.addSend(from: a1, to: verb.id, level: 9)
        XCTAssertEqual(p.trackMix(a1).sends.first?.level, 4)
        try p.setSendLevel(send.id, of: a1, to: 0.3)
        try p.setSendPreFader(send.id, of: a1, true)
        XCTAssertEqual(p.trackMix(a1).sends, [AudioSend(id: send.id, submix: verb.id, level: 0.3, preFader: true)])
        XCTAssertThrowsError(try p.setSendLevel(send.id, of: a1, to: .nan))
        XCTAssertThrowsError(try p.setSendLevel(UUID(), of: a1, to: 1))
        XCTAssertThrowsError(try p.addSend(from: UUID(), to: verb.id))
        // A send at 0 isn't played.
        try p.setSendLevel(send.id, of: a1, to: 0)
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!).count, 1)
        try p.removeSend(send.id, from: a1)
        XCTAssertNil(p.mix.track(a1))
        XCTAssertThrowsError(try p.removeSend(send.id, from: a1))
        XCTAssertEqual(p.problems(), [])
    }

    func testFoldingGainsOnlyWithoutEffects() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let bus = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        try p.setTrackVolume(a1, to: 0.5)
        try p.setSubmixVolume(bus.id, to: 3)
        try p.setSubmixPan(bus.id, to: 1)
        let path = p.mixPaths(for: p.track(a1)!)[0]
        let (folded, gain) = path.foldingGains()
        XCTAssertEqual(gain, 1.5, accuracy: 1e-12)
        XCTAssertTrue(folded.stages.allSatisfy { $0.gain == 1 })
        XCTAssertEqual(folded.stages[1].pan, 1, "pans stay")
        try p.addMixEffect(.compressor, to: .master)
        let withFX = p.mixPaths(for: p.track(a1)!)[0]
        XCTAssertEqual(withFX.foldingGains().gain, 1)
        XCTAssertEqual(withFX.foldingGains().path, withFX)
    }

    /// The order the sound goes through: each stage's effects, then its gain, then its pan, then its meter.
    func testRenderRunsTheChainInOrder() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let bus = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        let trackFX = try p.addMixEffect(.highPass, to: .track(a1))
        let busFX = try p.addMixEffect(.lowPass, to: .submix(bus.id))
        let masterFX = try p.addMixEffect(.limiter, to: .master)
        try p.setTrackVolume(a1, to: 2)
        try p.setTrackPan(a1, to: 1)        // left off
        try p.setSubmixVolume(bus.id, to: 0.5)
        try p.setMasterVolume(3)
        let path = p.mixPaths(for: p.track(a1)!)[0]

        var log: [String] = []
        var metered: [MixStrip: Float] = [:]
        var sound: [[Float]] = [[1, 1], [1, 1]]
        path.render(&sound, effect: { effect, channels in
            // A stand-in for each effect: records what it got, then adds 1 (not linear, so the order shows).
            log.append("\(effect.kind.rawValue) \(channels[1][0])")
            for c in channels.indices { for i in channels[c].indices { channels[c][i] += 1 } }
        }, meter: { strip, channels in metered[strip] = channels[1][0] })
        // Right: (1 + 1) × 2 = 4 → +1 = 5, × 0.5 = 2.5 → +1 = 3.5, × 3 = 10.5. Left: the pan took it to 0 first.
        XCTAssertEqual(log, ["highPass 1.0", "lowPass 4.0", "limiter 2.5"])
        XCTAssertEqual(sound[1], [10.5, 10.5])
        XCTAssertEqual(sound[0][0], 4.5, accuracy: 1e-5)
        XCTAssertEqual(metered[.track(a1)], 4)
        XCTAssertEqual(metered[.submix(bus.id)], 2.5)
        XCTAssertEqual(metered[.master], 10.5)
        _ = (trackFX, busFX, masterFX)
    }

    func testCompoundClipContentGoesWhereItsTrackGoes() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        try p.insert(media: audio, inTrack: a1, at: .zero, mode: .nearestFree)
        try p.insert(media: video, inTrack: v1, at: .zero, mode: .nearestFree, linkSound: false)
        let bus = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        let fx = try p.addMixEffect(.equalizer, to: .track(a1))
        let clipID = p.tracks[1].clips[0].id
        try p.nest(clipIDs: [clipID])
        let flat = p.flattenedForPlayback()
        guard flat.tracks.count > p.tracks.count else { return XCTFail("no content tracks") }
        let hostID = p.tracks.first { t in t.clips.contains { p.isCompoundClip($0) } && t.kind == .audio }?.id
        let inner = flat.tracks.last!
        let paths = flat.mixPaths(for: inner)
        XCTAssertEqual(hostID, a1)
        do {
            XCTAssertEqual(paths.first?.stages.first?.role, .strip(.track(a1)), "metered as the compound clip's track")
            XCTAssertEqual(paths.first?.stages.first?.effects.map(\.id), [fx.id])
            XCTAssertEqual(paths.first?.stages.dropFirst().first?.role, .strip(.submix(bus.id)))
        }
        // Never saved: the project itself is unchanged.
        XCTAssertEqual(p.problems(), [])
    }

    func testPeakLimiterKeepsUnderTheCeilingWithNoDelay() {
        let limiter = PeakLimiter(sampleRate: 48_000)
        limiter.set(ceiling: -6, releaseMs: 50, inputGain: 6)
        let ceiling = Float(Mixer.gain(decibels: -6))
        var sound: [[Float]] = [(0..<4800).map { Float(sin(Double($0) * 0.05)) * 0.9 },
                                (0..<4800).map { Float(sin(Double($0) * 0.07)) * 0.3 }]
        let input = sound
        limiter.process(&sound)
        for c in 0..<2 { XCTAssertLessThanOrEqual(sound[c].map(abs).max()!, ceiling + 1e-6) }
        XCTAssertLessThan(limiter.gain, 1)
        // One gain for both channels (no delay): the ratio of the two channels is kept.
        for i in stride(from: 100, to: 4800, by: 97) where abs(input[1][i]) > 0.01 {
            XCTAssertEqual(sound[0][i] / sound[1][i], input[0][i] / input[1][i], accuracy: 1e-3)
        }
        // Quiet sound comes back to unity once released.
        limiter.set(ceiling: 0, releaseMs: 10, inputGain: 0)
        var quiet: [[Float]] = [[Float](repeating: 0.1, count: 48_000)]
        limiter.process(&quiet)
        XCTAssertEqual(quiet[0].last!, 0.1, accuracy: 1e-4)
        limiter.reset()
        XCTAssertEqual(limiter.gain, 1)
        XCTAssertEqual(AudioEffectKind.limiter.parameters.map(\.key), ["gain", "ceiling", "release"])
    }
}

/// Random routing edits for the random-edit test (EditTests.swift): submixes, outputs (loops tried too), sends, and
/// strip effects with keyframes, on any track, submix or the master, sometimes with things that aren't there.
enum MixRoutingEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, time: Time, dice: inout R) throws {
        let submixes = p.mix.submixes.map(\.id)
        func someSubmix() -> UUID? {
            switch Int.random(in: 0..<6, using: &dice) {
            case 0: return nil
            case 1: return UUID()
            default: return submixes.randomElement(using: &dice)
            }
        }
        let track = p.tracks.randomElement(using: &dice)!.id
        let number = Int.random(in: 0..<8, using: &dice) == 0 ? Double.nan : Double.random(in: -2...6, using: &dice)
        var strips: [MixStrip] = [.master, .track(track), .track(UUID())]
        strips += submixes.map { .submix($0) }
        let strip = strips.randomElement(using: &dice)!
        switch Int.random(in: 0..<12, using: &dice) {
        case 0: p.addSubmix(name: ["", "Dialogue", " "].randomElement(using: &dice)!)
        case 1: try p.removeSubmix(someSubmix() ?? UUID())
        case 2: try p.setSubmixOutput(someSubmix() ?? UUID(), to: someSubmix())
        case 3: try p.setTrackOutput(track, to: someSubmix())
        case 4:
            if let s = someSubmix() {
                switch Int.random(in: 0..<5, using: &dice) {
                case 0: try p.setSubmixVolume(s, to: number)
                case 1: try p.setSubmixPan(s, to: number)
                case 2: try p.setSubmixMuted(s, Bool.random(using: &dice))
                case 3: try p.setSubmixSolo(s, Bool.random(using: &dice), exclusive: Bool.random(using: &dice))
                default: try p.moveSubmix(s, to: Int.random(in: -1...4, using: &dice))
                }
            }
        case 5: try p.addSend(from: track, to: someSubmix() ?? UUID(), level: number, preFader: Bool.random(using: &dice))
        case 6:
            if let send = p.trackMix(track).sends.randomElement(using: &dice) {
                switch Int.random(in: 0..<3, using: &dice) {
                case 0: try p.setSendLevel(send.id, of: track, to: number)
                case 1: try p.setSendPreFader(send.id, of: track, Bool.random(using: &dice))
                default: try p.removeSend(send.id, from: track)
                }
            }
        case 7: try p.addMixEffect(AudioEffectKind.allCases.randomElement(using: &dice)!, to: strip)
        default:
            guard let effect = p.mixEffects(strip).randomElement(using: &dice) else { return }
            let key = (effect.kind.parameters.map(\.key) + ["nope"]).randomElement(using: &dice)!
            switch Int.random(in: 0..<8, using: &dice) {
            case 0: try p.removeMixEffect(effect.id, from: strip)
            case 1: try p.moveMixEffect(effect.id, in: strip, to: Int.random(in: -1...3, using: &dice))
            case 2: try p.setMixEffectEnabled(effect.id, in: strip, Bool.random(using: &dice))
            case 3: try p.setMixEffectKeyframing(Bool.random(using: &dice), parameter: key, of: effect.id, in: strip, at: time)
            case 4: try p.setMixEffectKeyframeEasing(.easeIn, parameter: key, of: effect.id, in: strip, at: time)
            case 5: try p.removeMixEffectKeyframe(parameter: key, of: effect.id, in: strip, at: time)
            default:
                let value = Int.random(in: 0..<8, using: &dice) == 0 ? Double.nan : Double.random(in: -100...20000, using: &dice)
                try p.setMixEffectParameter(key, of: effect.id, in: strip, to: value,
                                            at: Bool.random(using: &dice) ? time : nil)
            }
        }
    }
}

final class MixRoutingSilenceTests: XCTestCase {
    func testAFaderAtZeroLeavesItsPathOut() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let verb = p.addSubmix()
        try p.addSend(from: a1, to: verb.id, preFader: true)
        try p.setTrackVolume(a1, to: 0)
        // The output is silent, the pre-fader send still heard.
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!).map(\.send), [p.trackMix(a1).sends[0].id])
        XCTAssertEqual(p.mixGain(of: p.track(a1)!), 0)
        try p.setMasterVolume(0)
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!), [])
    }
}

/// Fader and pan automation on tracks, submixes and the master.
final class MixAutomationTests: XCTestCase {
    /// The frame `n` of the project, as a timeline time.
    private func frame(_ p: Project, _ n: Int) -> Time { p.settings.frameRate.time(ofFrame: Int64(n)) }

    func testAutomationWritesSnapsClampsAndKeepsTheLastOnAFrame() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let f = p.settings.frameRate.frame
        // Off the frame (snapped), out of range (clamped), two on frame 10 (the last wins), not in order.
        try p.setMixAutomation([(frame(p, 20), 5), (frame(p, 10) + Time(flicks: f.flicks / 4), 0.2),
                                (frame(p, 10), 0.4), (frame(p, 0), -1)], parameter: .volume, strip: .track(a1))
        XCTAssertEqual(p.mixAutomation(.volume, of: .track(a1)).map(\.time), [frame(p, 0), frame(p, 10), frame(p, 20)])
        XCTAssertEqual(p.mixAutomation(.volume, of: .track(a1)).map(\.value), [0, 0.4, 4])
        XCTAssertEqual(p.mixAutomation(.pan, of: .track(a1)), [])
        XCTAssertEqual(p.mixAutomationValue(.volume, strip: .track(a1), at: frame(p, 5)) ?? -1, 0.2, accuracy: 1e-12)
        XCTAssertNil(p.mixAutomationValue(.pan, strip: .track(a1), at: frame(p, 5)))
        XCTAssertEqual(p.problems(), [])
        // A locked track can still have its fader automated, as it can be moved.
        p.tracks[1].locked = true
        try p.setMixAutomation([(frame(p, 30), -3)], parameter: .pan, strip: .track(a1))
        XCTAssertEqual(p.mixAutomation(.pan, of: .track(a1)).map(\.value), [-1])
    }

    func testAutomationPassReplacesOnlyWhatItCovers() throws {
        var (p, _, _, _, _, _) = makeProject()
        let bus = p.addSubmix()
        try p.setMixAutomation([(frame(p, 0), 1), (frame(p, 10), 0), (frame(p, 20), 1), (frame(p, 30), 0), (frame(p, 40), 1)],
                               parameter: .pan, strip: .submix(bus.id))
        // A second pass over frames 10…30 (both ends included) takes the place of what was there.
        try p.setMixAutomation([(frame(p, 30), -0.5), (frame(p, 10), 0.2)], parameter: .pan, strip: .submix(bus.id))
        let keys = p.mixAutomation(.pan, of: .submix(bus.id))
        XCTAssertEqual(keys.map(\.time), [frame(p, 0), frame(p, 10), frame(p, 30), frame(p, 40)])
        XCTAssertEqual(keys.map(\.value), [1, 0.2, -0.5, 1])
        XCTAssertTrue(keys.allSatisfy { $0.easing == .linear })
        XCTAssertEqual(p.problems(), [])
    }

    func testAutomationIsThinned() throws {
        var (p, _, _, _, _, _) = makeProject()
        // A steady fade recorded on every frame keeps only its two ends.
        let ramp = (0...60).map { (time: frame(p, $0), value: 1 - Double($0) / 60) }
        try p.setMixAutomation(ramp, parameter: .volume, strip: .master)
        XCTAssertEqual(p.mixAutomation(.volume, of: .master).map(\.time), [frame(p, 0), frame(p, 60)])
        // A bend keeps its corner; a wobble under the tolerance is smoothed away, one over it is kept.
        try p.clearMixAutomation(parameter: .volume, strip: .master)
        let bend = (0...20).map { n -> (time: Time, value: Double) in
            let line: Double = Double(n <= 10 ? n : 20 - n) / 10
            let wobble: Double = n == 5 ? 0.009 : n == 15 ? 0.02 : 0
            return (frame(p, n), line + wobble)
        }
        try p.setMixAutomation(bend, parameter: .volume, strip: .master)
        XCTAssertEqual(p.mixAutomation(.volume, of: .master).map(\.time), [0, 10, 14, 15, 16, 20].map { frame(p, $0) })
        // The pan's tolerance is finer.
        XCTAssertEqual(Project.thinned([0, 1, 2].map { Keyframe(time: frame(p, $0), value: [0, 0.007, 0][$0]) },
                                       tolerance: MixAutomationParameter.pan.thinningTolerance).count, 3)
        XCTAssertEqual(Project.thinned([0, 1, 2].map { Keyframe(time: frame(p, $0), value: [0, 0.007, 0][$0]) },
                                       tolerance: MixAutomationParameter.volume.thinningTolerance).count, 2)
    }

    func testAutomationRefusalsAndClear() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let before = p
        let refusals: [(EditError, () throws -> Void)] = [
            (.outOfRange, { try p.setMixAutomation([], parameter: .volume, strip: .master) }),
            (.outOfRange, { try p.setMixAutomation([(.zero, .nan)], parameter: .volume, strip: .track(a1)) }),
            (.outOfRange, { try p.setMixAutomation([(.zero, 0)], parameter: .pan, strip: .master) }),
            (.outOfRange, { try p.setMixAutomation([(s(-1), 1)], parameter: .volume, strip: .master) }),
            (.outOfRange, { try p.clearMixAutomation(parameter: .pan, strip: .master) }),
            (.noSuchTrack, { try p.setMixAutomation([(.zero, 1)], parameter: .volume, strip: .track(UUID())) }),
            (.noSuchTrack, { try p.setMixAutomation([(.zero, 1)], parameter: .volume, strip: .submix(UUID())) }),
            (.noSuchTrack, { try p.clearMixAutomation(parameter: .volume, strip: .submix(UUID())) }),
        ]
        for (error, edit) in refusals { XCTAssertThrowsError(try edit()) { XCTAssertEqual($0 as? EditError, error) } }
        XCTAssertEqual(p, before)
        // Clearing what isn't there is fine; clearing the only thing set leaves no entry and no "mix".
        try p.clearMixAutomation(parameter: .pan, strip: .track(a1))
        try p.setMixAutomation([(.zero, 0.5), (s(1), 1)], parameter: .volume, strip: .track(a1))
        XCTAssertFalse(p.mix.isEmpty)
        try p.clearMixAutomation(parameter: .volume, strip: .track(a1))
        XCTAssertNil(p.mixStore)
        XCTAssertEqual(p, before)
    }

    func testPathsCarryAutomationButNotOnPreFaderSends() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let bus = p.addSubmix(), verb = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        let post = try p.addSend(from: a1, to: verb.id, level: 0.5)
        let pre = try p.addSend(from: a1, to: verb.id, level: 0.5, preFader: true)
        try p.setMixAutomation([(.zero, 0.5), (s(1), 1)], parameter: .volume, strip: .track(a1))
        try p.setMixAutomation([(.zero, -1), (s(1), 1)], parameter: .pan, strip: .track(a1))
        try p.setMixAutomation([(.zero, 2), (s(2), 0)], parameter: .volume, strip: .submix(bus.id))
        try p.setMixAutomation([(.zero, 0.25)], parameter: .pan, strip: .submix(bus.id))
        try p.setMixAutomation([(s(3), 0.75), (s(4), 1)], parameter: .volume, strip: .master)
        let track = p.mixAutomation(.volume, of: .track(a1)), trackPan = p.mixAutomation(.pan, of: .track(a1))
        let master = p.mixAutomation(.volume, of: .master)

        let paths = p.mixPaths(for: p.track(a1)!)
        XCTAssertEqual(paths.map(\.send), [nil, post.id, pre.id])
        XCTAssertTrue(paths.allSatisfy(\.hasAutomation))
        let main = paths[0]
        XCTAssertEqual(main.stages.map(\.gainKeyframes), [track, p.mixAutomation(.volume, of: .submix(bus.id)), master])
        XCTAssertEqual(main.stages.map(\.panKeyframes), [trackPan, p.mixAutomation(.pan, of: .submix(bus.id)), []])
        // The static fader values stay as they were.
        XCTAssertEqual(main.stages.map(\.gain), [1, 1, 1])
        // Post-fader: the track's automation, then none on the send's level. Pre-fader: none before the level.
        XCTAssertEqual(paths[1].stages.map(\.gainKeyframes), [track, [], [], master])
        XCTAssertEqual(paths[1].stages[0].panKeyframes, trackPan)
        XCTAssertEqual(paths[2].stages.map(\.gainKeyframes), [[], [], [], master])
        XCTAssertEqual(paths[2].stages[0].panKeyframes, [])
        // A gain that moves can't be folded into the clips' volume.
        XCTAssertEqual(main.foldingGains().gain, 1)
        XCTAssertEqual(main.foldingGains().path, main)
    }

    func testAutomationKeepsAPathWithItsFaderDown() throws {
        var (p, _, _, _, _, a1) = makeProject()
        try p.setTrackVolume(a1, to: 0)
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!), [])
        // The fader is at 0 but its automation opens it: heard.
        try p.setMixAutomation([(.zero, 0), (s(1), 1)], parameter: .volume, strip: .track(a1))
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!).count, 1)
        // Automation that never opens it: still left out.
        try p.setMixAutomation([(.zero, 0), (s(1), 0)], parameter: .volume, strip: .track(a1))
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!), [])
        // Automation on one strip doesn't bring back a path whose other fader is down.
        try p.setMixAutomation([(.zero, 1)], parameter: .volume, strip: .track(a1))
        try p.setMasterVolume(0)
        XCTAssertEqual(p.mixPaths(for: p.track(a1)!), [])
    }

    func testAutomationSavesOnlyWhenSetAndOpensAgain() throws {
        var (p, _, _, _, _, a1) = makeProject()
        let bus = p.addSubmix(name: "Bus")
        try p.setTrackOutput(a1, to: bus.id)
        let plain = try ProjectFile.encode(p)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("Keyframes\""))
        try p.setMixAutomation([(.zero, 0.5), (s(1), 1)], parameter: .volume, strip: .track(a1))
        try p.setMixAutomation([(.zero, -1), (s(1), 1)], parameter: .pan, strip: .submix(bus.id))
        try p.setMixAutomation([(.zero, 2)], parameter: .volume, strip: .master)
        let text = String(decoding: try ProjectFile.encode(p), as: UTF8.self)
        for key in ["volumeKeyframes", "panKeyframes", "masterVolumeKeyframes"] { XCTAssertTrue(text.contains(key), key) }
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        // Taken away again, the file is byte for byte what it was.
        try p.clearMixAutomation(parameter: .volume, strip: .track(a1))
        try p.clearMixAutomation(parameter: .pan, strip: .submix(bus.id))
        try p.clearMixAutomation(parameter: .volume, strip: .master)
        XCTAssertEqual(try ProjectFile.encode(p), plain)
    }

    func testAutomationOutOfOrderIsAProblem() throws {
        var (p, _, _, _, _, a1) = makeProject()
        try p.setMixAutomation([(.zero, 0.5), (s(1), 1)], parameter: .volume, strip: .track(a1))
        var routing = p.mix
        routing.tracks[0].volumeKeyframes.reverse()
        routing.masterVolumeKeyframes = [Keyframe(time: .zero, value: 5)]
        p.mix = routing
        XCTAssertEqual(p.problems().filter { $0.hasPrefix("automation") }.count, 2)
    }
}
