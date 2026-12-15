import XCTest
@testable import EditorCore

final class ZZBenchTests: XCTestCase {
    func big() -> Project {
        var p = Project(name: "Big")
        var media: [MediaItem] = []
        for i in 0..<300 {
            media.append(MediaItem(name: "m\(i)", kind: .video, fileName: "m\(i).mov", duration: s(60), width: 1920, height: 1080, frameRate: .fps30, hasAudio: true))
        }
        p.media = media
        p.tracks = []
        for t in 0..<6 {
            var track = Track(kind: .video, name: "V\(t)")
            var at = Time.zero
            for c in 0..<150 {
                var clip = Clip(mediaID: media[(t * 150 + c) % 300].id, start: at, duration: s(2))
                clip.opacity = 0.9
                track.clips.append(clip)
                at = at + s(2.5)
            }
            p.tracks.append(track)
        }
        for t in 0..<4 {
            var track = Track(kind: .audio, name: "A\(t)")
            var at = Time.zero
            for c in 0..<150 {
                track.clips.append(Clip(mediaID: media[(t * 150 + c) % 300].id, start: at, duration: s(2)))
                at = at + s(2.5)
            }
            p.tracks.append(track)
        }
        return p
    }
    func time(_ name: String, _ n: Int = 20, _ body: () throws -> Void) rethrows {
        let start = Date()
        for _ in 0..<n { try body() }
        print("BENCH \(name): \(String(format: "%.3f", Date().timeIntervalSince(start) * 1000 / Double(n))) ms")
    }
    func testBench() throws {
        let p = big()
        var q = p; q.tracks[0].clips[3].opacity = 0.5
        print("clips", p.tracks.map(\.clips.count).reduce(0,+))
        time("equal (differs late)") { _ = p == q }
        var r = p; r.tracks[9].clips[149].volume = 0.5
        time("equal (differs at end)") { _ = p == r }
        let p2 = big()
        time("equal identical copy") { _ = p == p }
        _ = p2
        time("hash") { var h = Hasher(); h.combine(p); _ = h.finalize() }
        try time("encode", 5) { _ = try ProjectFile.encode(p) }
        let data = try ProjectFile.encode(p)
        print("bytes", data.count)
        try time("decode", 5) { _ = try ProjectFile.decode(data) }
        time("videoSegments", 5) { _ = RenderPlan.videoSegments(p) }
        time("flattened") { _ = p.flattenedForPlayback() }
        time("mediaItem all clips") { for t in p.tracks { for c in t.clips { _ = p.mediaItem(c.mediaID) } } }
        time("playedTransitions") { for i in p.tracks.indices { _ = p.playedTransitions(trackIndex: i) } }
        time("playsOwnSound") { for t in p.tracks { for c in t.clips { _ = p.playsOwnSound(c) } } }
        time("problems", 3) { _ = p.problems() }
        time("timingAnyHashable") {
            var out: [AnyHashable] = [p.settings.frameRate, p.media.count]
            for track in p.tracks {
                out.append([track.id, track.kind, track.hidden, track.muted, track.clips.count] as [AnyHashable])
                for c in track.clips {
                    let audible = c.volume > 0 || c.keyframes.volume.contains { $0.value > 0 }
                    out.append([c.id, c.mediaID, c.start, c.duration, c.sourceStart, c.speed, c.muted, audible,
                                c.transitionIn, c.speedRamp, c.reversed, c.freeze, c.slowMotionQuality] as [AnyHashable])
                }
            }
            _ = out == out
        }
        time("renderUnits", 2) { _ = RenderCachePlan.units(p, settings: RenderCacheSettings(width: 960, height: 540, salt: "x")) }
        let segs = RenderPlan.videoSegments(p)
        let st = RenderCacheSettings(width: 960, height: 540, salt: "x")
        print("segments", segs.count)
        var prints: [Data] = []
        time("fingerprints", 2) { prints = segs.map { RenderCachePlan.fingerprint($0, range: $0.range, in: p, settings: st) } }
        print("fp bytes", prints.map(\.count).reduce(0,+))
        time("sha", 2) { for d in prints { _ = SHA256Digest.hex(d) } }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let clips = p.tracks.flatMap(\.clips)
        time("clip json roundtrip", 2) { for c in clips { let d = try! enc.encode([c]); _ = try! JSONSerialization.jsonObject(with: d) } }
        RenderCachePlan.HashMemo.shared.removeAll()
        time("renderUnits cold", 1) { _ = RenderCachePlan.units(p, settings: st) }
        time("renderUnits warm", 3) { _ = RenderCachePlan.units(p, settings: st) }
        var e = p; e.tracks[2].clips[40].opacity = 0.3
        time("renderUnits one edit", 1) { _ = RenderCachePlan.units(e, settings: st) }
        time("mixPaths") { for t in p.tracks { _ = p.mixPaths(for: t) } }
    }
}
