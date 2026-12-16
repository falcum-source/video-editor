import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class GradeRenderCacheTests: XCTestCase {
    func testLongTakeRefreshesPinnedUnitsAfterGradeChangesAndReusesExactUndo() throws {
        // Exercise partial hashing during a drag on a two-hour 4K take without decoding it.
        let duration = Time(seconds: 7200)
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: duration,
                             width: 3840, height: 2160, frameRate: .fps60)
        var project = Project(name: "Grade", settings: ProjectSettings(width: item.width, height: item.height, frameRate: .fps60))
        project.media = [item]
        let lane = project.videoTracks[0].id
        let clip = try project.insert(media: item.id, inTrack: lane, at: .zero)
        _ = try project.insert(media: item.id, inTrack: lane, at: duration)
        let settings = RenderCacheSettings(width: 1920, height: 1080, salt: RenderCacheController.rendererVersion)
        let hue = HueCurve(points: [CurvePoint(0, 1.2), CurvePoint(0.5, 0.8)])
        let level = LevelCurve(points: [CurvePoint(0, 1.3), CurvePoint(1, 0.7)])
        var key = HSLSecondary(hue: 12)
        key.temperature = 0.2
        var grade = ColorGrade(curves: ColorCurves(hueVsHue: hue, hueVsLuma: hue, lumaVsSaturation: level,
                                                 saturationVsSaturation: level), secondary: key)
        grade.tone.highlights = 0.3
        grade.creative.vibrance = 0.2
        grade.lift.red = 0.1
        grade.vignette.amount = 0.2
        try project.setGrade(grade, of: clip.id)

        let starts: Set<Time> = [.zero, Time(seconds: 3600), Time(seconds: 7195), duration]
        func selected(_ p: Project) -> [RenderUnit] {
            RenderCachePlan.units(p, settings: settings, hashing: { starts.contains($0.start) }).filter { !$0.hash.isEmpty }
        }
        let original = selected(project)
        XCTAssertEqual(original.count, 4)
        let warm = Set(original.map(\.hash))
        XCTAssertEqual(warm.count, 4)
        func check(_ edit: (inout ColorGrade) -> Void, line: UInt = #line) throws {
            var next = grade
            edit(&next)
            var changed = project
            try changed.setGrade(next, of: clip.id)
            let new = selected(changed)
            XCTAssertEqual(new.map(\.range), original.map(\.range), line: line)
            XCTAssertEqual(new.last, original.last, "The adjacent ungraded clip remains warm", line: line)
            for unit in new.dropLast() {
                XCTAssertFalse(warm.contains(unit.hash), "Stale grade at \\(unit.range.start.seconds)", line: line)
            }
            XCTAssertEqual(selected(project), original, line: line)
        }
        for section in GradeSection.allCases { try check { $0.off = [section] } }
        try check { $0.curves.hueVsHue = .identity }
        try check { $0.curves.hueVsLuma = .identity }
        try check { $0.curves.lumaVsSaturation = .identity }
        try check { $0.curves.saturationVsSaturation = .identity }
        try check { $0.secondary?.blur = 0.5 }
        try check { $0.secondary?.contrast = 0.5 }
        try check { $0.secondary?.tint = 0.3 }
        try check { $0.secondary?.temperature = 0.4 }
        try check { $0.secondary?.showMask = true }

        // A cache keyed on the legacy first correction misses both rearrangements
        // and mask changes elsewhere in a stack.
        var sky = HSLSecondary(hue: 200)
        sky.brightness = -0.25
        var skin = HSLSecondary(hue: 30)
        skin.tint = 0.1
        var maskedSky = sky
        maskedSky.showMask = true
        var seen = warm
        for stack in [[key, sky, skin], [key, skin, sky], [key, skin, maskedSky]] {
            var next = grade
            next.secondaries = stack
            var edited = project
            try edited.setGrade(next, of: clip.id)
            let units = selected(edited)
            XCTAssertEqual(units.last, original.last)
            XCTAssertEqual(units.count, original.count)
            let hashes = Set(units.dropLast().map(\.hash))
            XCTAssertTrue(hashes.isDisjoint(with: seen))
            seen.formUnion(hashes)
        }
        XCTAssertEqual(selected(project), original)

        var previews = Set<String>()
        for mode in SecondaryPreview.allCases {
            var preview = project
            var active = grade
            active.secondary?.showMask = true
            active.secondary?.maskPreview = mode
            try preview.setGrade(active, of: clip.id)
            let hashes = Set(selected(preview).dropLast().map(\.hash))
            XCTAssertTrue(hashes.isDisjoint(with: warm))
            XCTAssertTrue(hashes.isDisjoint(with: previews))
            previews.formUnion(hashes)
        }
    }

    func testPinnedMovieStopsSubstitutingWhenMaskOrCurveChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Pinned mask", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let settings = RenderCacheSettings(width: 640, height: 360, salt: RenderCacheController.rendererVersion)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let source = root.appendingPathComponent("movie.mp4")
        try await SampleMedia.makeVideo(at: source, width: 640, height: 360, seconds: 1, fps: 30, color: SampleMedia.demoRed)
        let item = try await library.importFile(at: source)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        var key = HSLSecondary(hue: 0)
        key.showMask = true
        key.maskPreview = .whiteOnBlack
        var first = HSLSecondary(hue: 0)
        first.temperature = 0.2
        var grade = ColorGrade(secondaries: [first, key])
        grade.curves.hueVsHue = HueCurve(points: [CurvePoint(0, 1.2)])
        try project.setGrade(grade, of: clip.id)
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first)
        let cache = RenderCacheStore(projectID: project.id, root: root.appendingPathComponent("Render"))
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true)
        // A real video track stands in for the cached preview. Only the selected source matters.
        try FileManager.default.copyItem(at: library.url(item), to: cache.url(for: unit.hash))
        let opened = await cache.open(unit.hash)
        let file = try XCTUnwrap(opened)
        var units = RenderedUnits(settings: settings, files: [unit.hash: file],
                                  plan: { RenderCachePlan.units($0, settings: settings, hashing: $1) })
        units.pinned = [RenderPlacement(range: unit.range, hash: unit.hash)]
        let resolver = MediaResolver.originals(library).rendering(units)
        func sourceID(_ p: Project) throws -> UUID {
            let built = try XCTUnwrap(CompositionBuilder.build(p, library: library, filler: nil, media: resolver))
            let instruction = try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
            return try XCTUnwrap(instruction.layers.first?.clip.mediaID)
        }
        XCTAssertEqual(try sourceID(project), RenderSubstitution.mediaID)
        XCTAssertEqual(try sourceID(project.withoutGradePreviews()), item.id)
        var changed = project
        grade.curves.hueVsHue = .identity
        try changed.setGrade(grade, of: clip.id)
        XCTAssertEqual(try sourceID(changed), item.id)
        XCTAssertEqual(try sourceID(project), RenderSubstitution.mediaID)
    }
}
