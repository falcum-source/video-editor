import EditorCore
import XCTest
@testable import Editor

final class PictureRevisionTests: XCTestCase {
    func testCacheEncodingNeverConvertsHDRToAnSDRFallback() {
        for hevc in [true, false] {
            XCTAssertEqual(ColorPipeline.sdr.cacheRange(hevc: hevc), .sdr)
            XCTAssertEqual(ColorPipeline.sdrToneMapped.cacheRange(hevc: hevc), .sdr)
            XCTAssertEqual(ColorPipeline.hdr(.hlg).cacheRange(hevc: hevc), hevc ? .hlg : nil)
            XCTAssertEqual(ColorPipeline.hdr(.pq).cacheRange(hevc: hevc), hevc ? .pq : nil)
        }
    }

    func testInPlaceReplacementInvalidatesOnlyTheAffectedVideoUnitsAcrossPipelines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 1, count: 4096).write(to: url)
        let old = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        try Data(repeating: 2, count: 4096).write(to: url, options: .atomic)
        let new = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        XCTAssertNotEqual(old, new)

        var project = Project(name: "Replacement")
        var a = MediaItem(name: "A", kind: .video, fileName: url.lastPathComponent, duration: Time(seconds: 2),
                          width: 1920, height: 1080, frameRate: .fps60)
        a.color = MediaColorInfo(transfer: .hlg, primaries: .rec2020)
        let b = MediaItem(name: "B", kind: .video, fileName: "b.mov", duration: a.duration,
                          width: 1920, height: 1080, frameRate: .fps60)
        project.media = [a, b]
        let track = project.videoTracks[0].id
        let first = try project.insert(media: a.id, inTrack: track, at: .zero)
        _ = try project.addEffect(.removeBackground, to: first.id)
        _ = try project.insert(media: b.id, inTrack: track, at: first.end)
        let settings = RenderCacheSettings(width: 960, height: 540, salt: "test")
        let before = PictureRevisions([:], videos: [a.id: old, b.id: old])
        let after = PictureRevisions([:], videos: [a.id: new, b.id: old])
        var hashes = Set<String>()
        for range in ProjectDynamicRange.allCases {
            project.setDynamicRange(range)
            let initial = before.units(project, settings: settings)
            let replaced = after.units(project, settings: settings)
            XCTAssertGreaterThanOrEqual(initial.count, 2)
            XCTAssertEqual(initial, before.units(project, settings: settings))
            XCTAssertNotEqual(initial.first?.hash, replaced.first?.hash)
            XCTAssertNotEqual(initial.first?.hash, PictureRevisions.empty.units(project, settings: settings).first?.hash)
            XCTAssertEqual(initial.last, replaced.last)
            let pinned = after.units(project, settings: settings, hashing: { $0.start == .zero })
            XCTAssertEqual(pinned.first, replaced.first)
            XCTAssertEqual(pinned.last?.hash, "")
            hashes.insert(try XCTUnwrap(initial.first?.hash))
        }
        XCTAssertEqual(hashes.count, ProjectDynamicRange.allCases.count)
        XCTAssertEqual(project.media, [a, b])
    }
}
