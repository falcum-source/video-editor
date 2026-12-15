import XCTest
@testable import EditorCore

final class RenderPlanningTests: XCTestCase {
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
    func testPlanMatchesUncachedHashesAfterEdit() {
        var project = big()
        let settings = RenderCacheSettings(width: 960, height: 540, salt: "test")
        let before = RenderCachePlan.units(project, settings: settings)
        project.tracks[0].clips[3].opacity = 0.5
        let after = RenderCachePlan.units(project, settings: settings)
        XCTAssertEqual(before.count, after.count)
        XCTAssertEqual(zip(before, after).filter { $0.hash != $1.hash }.count, 1)
        let segments = RenderPlan.videoSegments(project)
        XCTAssertEqual(after.map(\.hash), segments.map {
            RenderCachePlan.hash($0, range: $0.range, in: project, settings: settings)
        })
    }

    /// Run with RENDER_BENCH=1 and swift test -c release --filter RenderPlanningTests.testTiming
    func testTiming() throws {
        guard ProcessInfo.processInfo.environment["RENDER_BENCH"] == "1" else { return }
        var p = big()
        let settings = RenderCacheSettings(width: 960, height: 540, salt: "timing")
        for i in 0...6 {
            p.tracks[0].clips[3].opacity = Double(i) / 10
            let start = DispatchTime.now().uptimeNanoseconds
            let units = RenderCachePlan.units(p, settings: settings)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            print("PLAN", i, units.count, Double(elapsed) / 1e6, "ms")
        }
    }
}
