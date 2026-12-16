import EditorCore
import XCTest
@testable import Editor

final class ClipSoundIndexTests: XCTestCase {
    private func check(_ project: Project, file: StaticString = #filePath, line: UInt = #line) {
        let index = ClipSoundIndex(project.tracks)
        let items = Dictionary(uniqueKeysWithValues: project.media.map { ($0.id, $0) })
        for track in project.tracks {
            for clip in track.clips {
                XCTAssertEqual(index.playsOwnSound(clip, on: track.kind, item: items[clip.mediaID]),
                               project.playsOwnSound(clip), "\(track.name) at \(clip.start)", file: file, line: line)
            }
        }
    }

    private func recording(rate: FrameRate = .fps60, seconds: Double = 60) -> MediaItem {
        var item = MediaItem(name: "Replay", kind: .video, fileName: "Replay.mov", duration: Time(seconds: seconds),
                             width: 1920, height: 1080, frameRate: rate, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        return item
    }

    func testSplitMergedMutedAndUnlinkedPartners() throws {
        var project = Project(name: "Replay")
        let item = recording()
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero, streams: .separate)
        check(project)
        XCTAssertEqual(project.audioTracks.flatMap(\.clips).count, 2)
        let first = ClipSoundIndex(project.tracks)
        let audio = try project.mergeAudioStreams(video.id)
        check(project)
        project.tracks[0].hidden = true
        project.tracks[1].muted = true
        try project.setClipEnabled(audio.id, to: false)
        check(project)
        check(project.flattenedForPlayback())
        try project.unlink(video.id)
        check(project)
        XCTAssertTrue(project.playsOwnSound(try XCTUnwrap(project.clip(video.id))))
        XCTAssertFalse(first.playsOwnSound(video, on: .video, item: item))
    }

    func testNestedSourceAndItsFlattenedPlaybackUseTheirOwnTracks() throws {
        var project = Project(name: "Nested")
        let item = recording(rate: FrameRate(120))
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero)
        let compound = try project.nest(clipIDs: [video.id])
        let sequence = try XCTUnwrap(project.clip(compound)?.mediaID)
        _ = try project.insert(media: sequence, inTrack: project.tracks[0].id, at: item.duration)
        check(project)
        check(try XCTUnwrap(project.focused(on: sequence)))
        let flat = project.flattenedForPlayback()
        XCTAssertGreaterThan(flat.tracks.count, project.tracks.count)
        check(flat)
    }

    func testMatchingRequiresBothLinkAndSourceAndRespectsSilentMedia() {
        let item = recording()
        let other = recording()
        let silent = MediaItem(name: "Silent", kind: .video, fileName: "Quiet.mov", duration: item.duration)
        let song = MediaItem(name: "Song", kind: .audio, fileName: "Song.wav", duration: item.duration)
        let note = MediaItem(name: "Title", kind: .title, fileName: "", duration: item.duration)
        var project = Project(name: "Linked")
        project.media = [item, other, silent, song, note]
        let link = UUID()
        let sources = [item.id, other.id, silent.id, song.id, note.id, UUID(), item.id]
        var pictures = sources.enumerated().map { index, id in
            Clip(mediaID: id, start: Time(seconds: Double(index)), duration: Time(seconds: 1),
                 linkID: index == 0 ? link : nil)
        }
        pictures[6].freeze = true
        project.tracks[0].clips = pictures
        project.tracks[1].clips = [
            Clip(mediaID: other.id, start: .zero, duration: Time(seconds: 1), linkID: link),
            Clip(mediaID: item.id, start: Time(seconds: 1), duration: Time(seconds: 1), linkID: UUID())
        ]
        check(project)
        XCTAssertTrue(project.playsOwnSound(pictures[0]))
        project.tracks[1].clips[0].mediaID = item.id
        project.tracks[1].clips[0].muted = true
        check(project)
        XCTAssertFalse(project.playsOwnSound(pictures[0]))
    }

    func testTwoHoursOfLinkedReplayCuts() {
        for rate in [FrameRate.fps60, FrameRate(120)] {
            let item = recording(rate: rate, seconds: 7200)
            let links = (0..<1800).map { _ in UUID() }
            let tracks = (0..<3).map { row in
                let clips = links.enumerated().map { index, link in
                    let start = Time(seconds: Double(index * 4))
                    var clip = Clip(mediaID: item.id, start: start, duration: Time(seconds: 4),
                                    sourceStart: start, linkID: link)
                    if row > 0 { clip.audioStream = row - 1 }
                    return clip
                }
                return Track(kind: row == 0 ? .video : .audio, name: "Track \(row)", clips: clips)
            }
            let index = ClipSoundIndex(tracks)
            for track in tracks {
                let count = track.clips.filter { index.playsOwnSound($0, on: track.kind, item: item) }.count
                XCTAssertEqual(count, track.kind == .video ? 0 : links.count)
            }
        }
    }
}
