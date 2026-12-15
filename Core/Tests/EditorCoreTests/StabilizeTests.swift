import XCTest
@testable import EditorCore

/// Frames 1/30 s apart from `start`, each moved by `step(i)`.
private func analysis(frames: Int, media: UUID = UUID(), start: Time = .zero, aspect: Double = 16.0 / 9,
                      step: (Int) -> CameraPose) -> MotionAnalysis {
    let gap = FrameRate.fps30.frame
    let times = (0..<frames).map { start + Time(flicks: gap.flicks * Int64($0)) }
    let steps = (0..<frames).map { $0 == 0 ? CameraPose.identity : step($0) }
    return MotionAnalysis(mediaID: media, sourceRange: TimeRange(start: start, duration: Time(flicks: gap.flicks * Int64(frames))),
                          aspect: aspect, times: times, steps: steps)
}

private func assertPose(_ a: CameraPose, _ b: CameraPose, accuracy: Double = 1e-9, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.x, b.x, accuracy: accuracy, "x", file: file, line: line)
    XCTAssertEqual(a.y, b.y, accuracy: accuracy, "y", file: file, line: line)
    XCTAssertEqual(a.angle, b.angle, accuracy: accuracy, "angle", file: file, line: line)
    XCTAssertEqual(a.logScale, b.logScale, accuracy: accuracy, "scale", file: file, line: line)
}

final class StabilizeTests: XCTestCase {
    func testPosesComposeInvertAndFit() {
        let a = CameraPose(x: 0.1, y: -0.2, angle: 0.3, logScale: log(1.2))
        let b = CameraPose(x: -0.05, y: 0.07, angle: -0.1, logScale: log(0.9))
        let p = (0.3, -0.4)
        let ab = a.composed(after: b).apply(p.0, p.1)
        let step = b.apply(p.0, p.1), then = a.apply(step.x, step.y)
        XCTAssertEqual(ab.x, then.x, accuracy: 1e-12)
        XCTAssertEqual(ab.y, then.y, accuracy: 1e-12)
        assertPose(a.composed(after: a.inverse), .identity, accuracy: 1e-12)
        assertPose(a.inverse.composed(after: a), .identity, accuracy: 1e-12)

        // A clockwise quarter turn on a y-down picture takes right (1, 0) to down (0, 1).
        let turned = CameraPose(angle: .pi / 2).apply(1, 0)
        XCTAssertEqual(turned.x, 0, accuracy: 1e-12)
        XCTAssertEqual(turned.y, 1, accuracy: 1e-12)

        // Fitting gives back a known change from exact points; too few points give nothing.
        let from = [(x: -1.0, y: -1.0), (x: 1.0, y: -1.0), (x: 1.0, y: 1.0), (x: -1.0, y: 1.0), (x: 0.2, y: 0.1)]
        let to = from.map { a.apply($0.x, $0.y) }
        assertPose(CameraPose.fit(from: from, to: to)!, a, accuracy: 1e-9)
        XCTAssertNil(CameraPose.fit(from: [(x: 0, y: 0)], to: [(x: 1, y: 1)]))
        XCTAssertNil(CameraPose.fit(from: [(x: 0, y: 0), (x: 0, y: 0)], to: [(x: 1, y: 1), (x: 2, y: 2)]))
    }

    func testPixelAffineMatchesThePose() {
        // A 1920 × 1080 picture whose extent starts at the origin; Core Image's y points up.
        let pose = CameraPose(x: 0.05, y: 0.1, angle: 0.2, logScale: log(1.1))
        let m = pose.pixelAffine(midX: 960, midY: 540, height: 1080)
        for (px, py) in [(0.0, 0.0), (1920.0, 1080.0), (300.0, 900.0)] {
            let cx = m.a * px + m.c * py + m.tx, cy = m.b * px + m.d * py + m.ty
            // The same point in picture heights from the centre, y down.
            let p = pose.apply((px - 960) / 1080, -(py - 540) / 1080)
            XCTAssertEqual(cx, 960 + 1080 * p.x, accuracy: 1e-6)
            XCTAssertEqual(cy, 540 - 1080 * p.y, accuracy: 1e-6)
        }
        // Moving down in the editor is moving down (negative y) for Core Image.
        XCTAssertEqual(CameraPose(y: 0.1).pixelAffine(midX: 0, midY: 0, height: 1000).ty, -100, accuracy: 1e-9)
    }

    func testPathAddsUpSteps() {
        let a = analysis(frames: 5) { _ in CameraPose(x: 0.01) }
        XCTAssertEqual(a.path.map(\.x).map { ($0 * 1000).rounded() / 1000 }, [0, 0.01, 0.02, 0.03, 0.04])
        // A step that isn't a number is skipped, not spread.
        let broken = analysis(frames: 3) { $0 == 1 ? CameraPose(x: .nan) : CameraPose(x: 0.01) }
        XCTAssertEqual(broken.path.last!.x, 0.01, accuracy: 1e-12)
    }

    func testSmoothingKeepsAPanAndRemovesShake() {
        // A steady line is kept exactly, ends included (the ends are mirrored through the end values).
        let line = (0..<50).map { 0.3 + 0.02 * Double($0) }
        for (a, b) in zip(Stabilizer.smooth(line, sigma: 8), line) { XCTAssertEqual(a, b, accuracy: 1e-12) }
        // Shake around a line mostly goes.
        let shaky = line.enumerated().map { $0.element + ($0.offset % 2 == 0 ? 0.01 : -0.01) }
        let smoothed = Stabilizer.smooth(shaky, sigma: 4)
        for i in 10..<40 { XCTAssertEqual(smoothed[i], line[i], accuracy: 0.001) }
        // No smoothing, or too few values: unchanged.
        XCTAssertEqual(Stabilizer.smooth(shaky, sigma: 0), shaky)
        XCTAssertEqual(Stabilizer.smooth([1, 2], sigma: 5), [1, 2])
        XCTAssertEqual(Stabilizer.sigmaFrames(smoothness: 0, frameSeconds: 1.0 / 30), 0)
        XCTAssertEqual(Stabilizer.sigmaFrames(smoothness: 100, frameSeconds: 1.0 / 30), 60, accuracy: 1e-9)
    }

    func testRequiredZoom() {
        let aspect = 16.0 / 9
        XCTAssertEqual(Stabilizer.requiredZoom(for: .identity, aspect: aspect), 1, accuracy: 1e-12)
        // Moved a tenth of the height down: the top shows a gap of 0.1, so the frame must shrink to 0.8 of the
        // height about the centre: zoom 1/0.8.
        XCTAssertEqual(Stabilizer.requiredZoom(for: CameraPose(y: 0.1), aspect: aspect), 1 / 0.8, accuracy: 1e-9)
        // Sideways: half width a/2 shrinks by 0.1 on one side.
        XCTAssertEqual(Stabilizer.requiredZoom(for: CameraPose(x: 0.1), aspect: aspect), (aspect / 2) / (aspect / 2 - 0.1), accuracy: 1e-9)
        // Zoomed in already by 1.25: nothing more needed.
        XCTAssertEqual(Stabilizer.requiredZoom(for: CameraPose(logScale: log(1.25)), aspect: aspect), 1, accuracy: 1e-9)
        // Zoomed out to 0.8: 1.25 brings it back.
        XCTAssertEqual(Stabilizer.requiredZoom(for: CameraPose(logScale: log(0.8)), aspect: aspect), 1.25, accuracy: 1e-9)
        // A small turn needs some zoom; check by brute force that the found zoom covers the frame's corners.
        let turn = CameraPose(angle: 0.05)
        let zoom = Stabilizer.requiredZoom(for: turn, aspect: aspect)
        XCTAssertGreaterThan(zoom, 1)
        let back = CameraPose(logScale: log(zoom)).composed(after: turn).inverse
        var worst = 0.0
        for c in [(-aspect / 2, -0.5), (aspect / 2, -0.5), (-aspect / 2, 0.5), (aspect / 2, 0.5)] {
            let p = back.apply(c.0, c.1)
            worst = max(worst, abs(p.x) / (aspect / 2), abs(p.y) / 0.5)
        }
        XCTAssertEqual(worst, 1, accuracy: 1e-9)
        // Moved further than half the frame: no zoom can hide it.
        XCTAssertEqual(Stabilizer.requiredZoom(for: CameraPose(y: 0.6), aspect: aspect), .infinity)
    }

    func testSolveSmoothsShakeAndKeepsPan() {
        // A pan to the right with shake on top.
        let a = analysis(frames: 120) { i in CameraPose(x: 0.004 + (i % 2 == 0 ? 0.006 : -0.006)) }
        let none = Stabilizer.solve(a, mode: .smooth, smoothness: 0, maxZoom: 1.5)
        XCTAssertTrue(none.corrections.allSatisfy { $0 == .identity || abs($0.x) < 1e-12 })
        XCTAssertEqual(none.zoom, 1, accuracy: 1e-9)

        let sol = Stabilizer.solve(a, mode: .smooth, smoothness: 30, maxZoom: 1.5)
        XCTAssertEqual(sol.corrections.count, 120)
        let corrected = zip(a.path, sol.corrections).map { $1.composed(after: $0).x }
        // After correction, the middle frames move by about the pan alone.
        for i in 30..<90 { XCTAssertEqual(corrected[i + 1] - corrected[i], 0.004, accuracy: 0.0015) }
        XCTAssertGreaterThan(sol.zoom, 1)
        XCTAssertLessThan(sol.zoom, 1.1)
        XCTAssertFalse(sol.edgesShow)
        // The zoom covers every frame.
        for c in sol.corrections { XCTAssertLessThanOrEqual(Stabilizer.requiredZoom(for: c, aspect: sol.aspect), sol.zoom + 1e-9) }

        // In between frames by straight lines; outside, the edge frames.
        let mid = sol.correction(at: Time(flicks: a.times[10].flicks + FrameRate.fps30.frame.flicks / 2))
        XCTAssertEqual(mid.x, (sol.corrections[10].x + sol.corrections[11].x) / 2, accuracy: 1e-12)
        XCTAssertEqual(sol.correction(at: -s(1)), sol.corrections[0])
        XCTAssertEqual(sol.correction(at: s(100)), sol.corrections.last!)
    }

    func testNoMotionAndTheZoomLimit() {
        // A slow drift down over two seconds; "no motion" holds the picture still, as far as the zoom allows.
        let drift = analysis(frames: 60) { _ in CameraPose(y: 0.002) }
        let held = Stabilizer.solve(drift, mode: .noMotion, smoothness: 50, maxZoom: 2)
        let still = zip(drift.path, held.corrections).map { $1.composed(after: $0) }
        for pose in still { XCTAssertEqual(pose.y, still[0].y, accuracy: 1e-9) }
        XCTAssertFalse(held.edgesShow)

        // A big shake with a tight zoom limit: the correction is eased off so the limit holds.
        let wild = analysis(frames: 90) { i in CameraPose(y: i % 10 == 0 ? 0.15 : -0.015) }
        let limited = Stabilizer.solve(wild, mode: .noMotion, smoothness: 50, maxZoom: 1.1)
        XCTAssertLessThanOrEqual(limited.zoom, 1.1 + 1e-9)
        for c in limited.corrections {
            XCTAssertLessThanOrEqual(Stabilizer.requiredZoom(for: c, aspect: limited.aspect), 1.1 + 1e-6)
        }
        XCTAssertTrue(limited.corrections.contains { abs($0.y) > 1e-4 }, "still corrects within the limit")
    }

    func testBoxesThroughTheCorrection() {
        let a = analysis(frames: 3) { _ in CameraPose(x: 0.1) }
        let sol = Stabilizer.solve(a, mode: .noMotion, smoothness: 0, maxZoom: 2)
        let box = PictureBox(centerX: 0.1, centerY: -0.2, width: 0.2, height: 0.1)
        let there = sol.stabilized(box, at: a.times[2], zoom: 1.2)
        let back = sol.unstabilized(there, at: a.times[2], zoom: 1.2)
        XCTAssertEqual(back.centerX, box.centerX, accuracy: 1e-12)
        XCTAssertEqual(back.centerY, box.centerY, accuracy: 1e-12)
        XCTAssertEqual(there.width, 0.24, accuracy: 1e-12)
        // A move in picture heights is a move of x / aspect in picture widths.
        let moved = box.mapped(by: CameraPose(x: 0.16), aspect: 1.6)
        XCTAssertEqual(moved.centerX, 0.2, accuracy: 1e-12)
    }

    func testFileRoundTrip() throws {
        let a = analysis(frames: 40, start: s(2)) { i in CameraPose(x: 0.001 * Double(i), y: -0.002, angle: 0.0005, logScale: 0.0001) }
        let back = try MotionAnalysis.decode(a.encoded())
        XCTAssertEqual(back.id, a.id)
        XCTAssertEqual(back.mediaID, a.mediaID)
        XCTAssertEqual(back.sourceRange, a.sourceRange)
        XCTAssertEqual(back.times, a.times)
        for (x, y) in zip(back.steps, a.steps) { assertPose(x, y, accuracy: 1e-6) }
        // Compact: well under 40 bytes a frame.
        XCTAssertLessThan(try a.encoded().count, 400 + 40 * 40)

        var json = try JSONSerialization.jsonObject(with: a.encoded()) as! [String: Any]
        json["format"] = MotionAnalysis.fileFormat + 1
        XCTAssertThrowsError(try MotionAnalysis.decode(JSONSerialization.data(withJSONObject: json))) {
            XCTAssertEqual($0 as? MotionAnalysis.Failure, .newerFormat(MotionAnalysis.fileFormat + 1))
        }
        json["format"] = 1
        json["times"] = Data([1, 2, 3]).base64EncodedString()
        XCTAssertThrowsError(try MotionAnalysis.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertTrue(a.covers(mediaID: a.mediaID, TimeRange(start: s(2.5), duration: s(0.5))))
        XCTAssertFalse(a.covers(mediaID: a.mediaID, TimeRange(start: s(1), duration: s(1))))
        XCTAssertFalse(a.covers(mediaID: UUID(), TimeRange(start: s(2.5), duration: s(0.5))))
    }

    func testClipSettingSurvivesEditsAndOldFiles() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let stab = Stabilization(analysisID: UUID(), clipID: clip.id, sourceRange: clip.sourceRange, smoothness: 500, crop: 0.5)
        try p.setStabilization(stab, of: clip.id)
        let set = p.clip(clip.id)!.stabilization!
        XCTAssertEqual(set.smoothness, 100)
        XCTAssertEqual(set.crop, 1)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)

        // In media time: a split's halves and a speed change keep it; `adjust` can't change it.
        let halves = try p.split(clip.id, at: s(4))
        XCTAssertEqual(p.clip(halves.right)?.stabilization, set)
        _ = try p.setSpeed(halves.right, 2)
        XCTAssertEqual(p.clip(halves.right)?.stabilization, set)
        try p.adjust(halves.left) { $0.stabilization = nil }
        XCTAssertEqual(p.clip(halves.left)?.stabilization, set)
        XCTAssertFalse(p.stabilizationNeedsAnalysis(halves.left))
        XCTAssertEqual(p.problems(), [])

        // Trimmed longer than what was analysed: it asks for a new analysis.
        var narrow = set
        narrow.sourceRange = TimeRange(start: s(1), duration: s(2))
        try p.setStabilization(narrow, of: halves.left)
        XCTAssertTrue(p.stabilizationNeedsAnalysis(halves.left))

        try p.setStabilization(nil, of: halves.left)
        XCTAssertNil(p.clip(halves.left)?.stabilization)

        // Only video: a picture and a sound clip refuse.
        let photo = try p.append(media: image, toTrack: v1)
        XCTAssertThrowsError(try p.setStabilization(stab, of: photo.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        let sound = p.linkedSound(of: p.clip(halves.right)!)!
        XCTAssertThrowsError(try p.setStabilization(stab, of: sound.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }

        // A file from before stabilisation.
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        XCTAssertNotNil(clips[1]["stabilization"])
        for i in clips.indices { clips[i]["stabilization"] = nil }
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(old.tracks[0].clips.allSatisfy { $0.stabilization == nil })

        // Out-of-range numbers put in by hand show as a problem.
        p.tracks[0].clips[1].stabilization?.crop = 9
        XCTAssertFalse(p.problems().isEmpty)
    }

    func testTimelineTimeOfMediaTime() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        _ = try p.trimStart(clip.id, to: s(2))
        _ = try p.setSpeed(clip.id, 2)
        let c = p.clip(clip.id)!
        for t in [c.start, c.start + s(1), c.end] { XCTAssertEqual(c.timelineTime(atSource: c.sourceTime(at: t)), t) }
    }
}
