import XCTest
@testable import EditorCore

final class TranscriptBlocksTests: XCTestCase {
    /// Clip.timelineWords always does the original sequential scan. This
    /// reference intentionally does not share the project-wide skip index.
    private func compare(_ p: Project, _ file: Transcript, line: UInt = #line) {
        let files = [file.mediaID: file]
        let order = Dictionary(p.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for audible in [false, true] {
            var expected: [TimelineWord] = []
            for (clip, trackID) in p.transcribedClips(audibleOnly: audible) where clip.mediaID == file.mediaID {
                expected += clip.timelineWords(file, trackID: trackID)
            }
            expected.sort {
                if $0.start != $1.start { return $0.start < $1.start }
                if $0.trackID != $1.trackID { return order[$0.trackID]! < order[$1.trackID]! }
                return $0.index < $1.index
            }
            let actual = p.timelineWords(files, audibleOnly: audible)
            XCTAssertEqual(actual.count, expected.count, line: line)
            if let mismatch = zip(actual, expected).first(where: { $0 != $1 }) {
                XCTFail("Expected \(mismatch.1), saw \(mismatch.0)", line: line)
            }
        }
    }

    func testBlockBoundariesOverlapsAndUnsortedWords() throws {
        var p = Project(name: "Boundary")
        let item = MediaItem(name: "Interview", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 300))
        p.media = [item]
        let second = Time(seconds: 1)
        let clips = [0, 63, 127, 191].enumerated().map { i, start in
            Clip(mediaID: item.id, start: Time(seconds: Double(i * 64)), duration: Time(seconds: 64),
                 sourceStart: Time(seconds: Double(start)))
        }
        p.tracks = [Track(kind: .audio, name: "Mic", clips: clips)]
        var words = (0..<256).map {
            TranscriptWord(text: "\($0)", start: Time(seconds: Double($0)), duration: $0 == 63 ? .zero : second)
        }
        // A word in a previous block reaches far past the last word of that block.
        words[126].duration = Time(seconds: 12)
        var file = Transcript(mediaID: item.id, locale: "en", words: words)
        compare(p, file)
        let result = p.timelineWords([item.id: file])
        XCTAssertTrue(result.contains { $0.clipID == clips[1].id && $0.index == 63 })
        XCTAssertTrue(result.contains { $0.clipID == clips[2].id && $0.index == 126 })
        // Imported duplicate track IDs use the first track position.
        var duplicate = p.tracks[0]
        duplicate.clips = [Clip(mediaID: item.id, start: .zero, duration: second)]
        var repeatedID = p
        repeatedID.tracks.append(duplicate)
        compare(repeatedID, file)
        // An out-of-order timestamp beyond the clip still terminates the original scan.
        file.words.swapAt(3, 250)
        compare(p, file)
        let nested = try p.nest(clipIDs: clips.map(\.id), name: "Interview")
        let scene = try XCTUnwrap(p.clip(nested))
        file.words = words
        compare(try XCTUnwrap(p.focused(on: scene.mediaID)), file)
        compare(p.flattenedForPlayback(), file)
    }

    func testRepeatedAndRemappedNTSCPlacementsMatchFullScans() {
        var seed: UInt64 = 572
        func pick(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % n
        }
        func frame(_ n: Int) -> Time { FrameRate.ntsc30.time(ofFrame: Int64(n)) }
        let item = MediaItem(name: "Take", kind: .audio, fileName: "take.wav", duration: frame(2000))
        for pass in 0..<12 {
            var p = Project(name: "Repeats", settings: .init(frameRate: .ntsc30))
            p.media = [item]
            p.tracks = []
            for lane in 0..<2 {
                var track = Track(kind: .audio, name: "Mic \(lane)", muted: lane == 1 && pass % 2 == 0)
                for j in 0..<12 {
                    var c = Clip(mediaID: item.id, start: frame(j * 50), duration: frame(50), sourceStart: frame(pick(1400)))
                    c.reversed = pick(2) == 1
                    if pick(3) == 0 {
                        c.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: frame(50), speed: 1.5)]
                    } else {
                        c.speed = [0.5, 1, 2][pick(3)]
                    }
                    track.clips.append(c)
                }
                p.tracks.append(track)
            }
            let words = (0..<400).map { i in
                TranscriptWord(text: "\(i)", start: frame(pick(1600)), duration: frame(pick(12)), speaker: pick(2))
            }
            let file = Transcript(mediaID: item.id, locale: "en", words: words)
            compare(p, file)
        }
    }
}
