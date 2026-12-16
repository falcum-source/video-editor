import EditorCore
import XCTest

final class ArchiveBeatGridTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    private func song() throws -> (Project, UUID) {
        var project = Project(name: "Waltz")
        project.settings.frameRate = .fps30
        let item = MediaItem(name: "Waltz", kind: .audio, fileName: "song.m4a", duration: t(8), hasAudio: true)
        project.media = [item]
        let grid = BeatGrid(bpm: 120, beats: (0...16).map { t(Double($0) / 2) },
                            beatsPerBar: 3, firstDownbeat: 1, confidence: 0.87)
        try project.setBeatGrid(grid, for: item.id)
        let forward = Clip(mediaID: item.id, start: .zero, duration: t(2), sourceStart: t(3))
        var reversed = Clip(mediaID: item.id, start: t(3), duration: t(1), sourceStart: t(3), speed: 2)
        reversed.reversed = true
        let audio = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        project.tracks[audio].clips = [forward, reversed]
        return (project, item.id)
    }

    func testTrimKeepsBarAccentsAcrossHandlesAndReversedReuse() throws {
        let (project, id) = try song()
        let original = project.timelineBeats()
        XCTAssertFalse(original.isEmpty)
        for handle in [t(0.5), t(0.25)] {
            let range = try XCTUnwrap(project.usedMediaRanges(handle: handle)[id])
            let cut = project.trimmingMedia([id: MediaTrim(range: range, fileName: "cut.m4a")])
            let restored = try ProjectFile.decode(ProjectFile.encode(cut))
            let grid = try XCTUnwrap(restored.mediaItem(id)?.beats)
            let onBeat = handle == t(0.5)
            let expected = onBeat ? [0, 0.5, 1, 1.5, 2, 2.5, 3] : [0.25, 0.75, 1.25, 1.75, 2.25]
            XCTAssertEqual(grid, BeatGrid(bpm: 120, beats: expected.map(t), beatsPerBar: 3,
                                          firstDownbeat: onBeat ? 2 : 1, confidence: 0.87))
            let beats = restored.timelineBeats()
            XCTAssertEqual(beats.map(\.time), original.map(\.time))
            XCTAssertEqual(beats.map(\.isDownbeat), original.map(\.isDownbeat))
            XCTAssertEqual(restored.problems(), [])
        }
    }

    func testNoRemainingBeatsClearsOnlyTheTrimmedFileGrid() throws {
        var (project, id) = try song()
        try project.setBeatGrid(BeatGrid(bpm: 120, beats: [t(1), t(6)]), for: id)
        XCTAssertEqual(project.trimmingMedia([:]).mediaItem(id)?.beats, project.mediaItem(id)?.beats)
        let trim = MediaTrim(range: TimeRange(start: t(3), end: t(5)), fileName: "quiet.m4a")
        XCTAssertNil(project.trimmingMedia([id: trim]).mediaItem(id)?.beats)
    }
}
