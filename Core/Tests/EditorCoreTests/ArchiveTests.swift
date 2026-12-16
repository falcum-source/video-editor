import XCTest
@testable import EditorCore

final class ArchiveTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Zip

    func testCRC32KnownValues() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
        // In pieces, of lengths that aren't multiples of eight, the same as at once.
        let bytes = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        var c = CRC32()
        c.update(bytes.prefix(13))
        c.update(bytes.dropFirst(13).prefix(500))
        c.update(bytes.dropFirst(513))
        XCTAssertEqual(c.value, CRC32.checksum(bytes))
    }

    private func roundTrip(zip64: Bool) throws {
        let source = folder.appendingPathComponent("big.bin")
        // Over one chunk, so the file is streamed in several pieces.
        let bytes = Data((0..<(ZipWriter.chunk + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try bytes.write(to: source)
        let url = folder.appendingPathComponent(zip64 ? "test64.zip" : "test.zip")
        let writer = try ZipWriter(url: url, codec: StubCodec())
        writer.forceZip64 = zip64
        let json = Data((String(repeating: "{}", count: 10) + String(repeating: " ", count: 600)).utf8)
        try writer.add(path: "manifest.json", data: json)
        try writer.add(path: "Media/clip ünïcode.mov", file: source)
        try writer.addDirectory(path: "LUTs")
        try writer.add(path: "empty.txt", data: Data())
        try writer.finish()

        let reader = try ZipReader(url: url, codec: StubCodec())
        XCTAssertEqual(reader.entries.map(\.path), ["manifest.json", "Media/clip ünïcode.mov", "LUTs/", "empty.txt"])
        XCTAssertEqual(try reader.data(XCTUnwrap(reader.entry("manifest.json"))), json)
        // Deflated on disk (the stub made it smaller), the same bytes back.
        XCTAssertEqual(reader.entry("manifest.json")?.method, ZipMethod.deflate.rawValue)
        XCTAssertEqual(try reader.data(XCTUnwrap(reader.entry("empty.txt"))), Data())
        XCTAssertTrue(reader.entry("LUTs/")?.isDirectory == true)
        let out = folder.appendingPathComponent("out/big.bin")
        var progressed: UInt64 = 0
        try reader.extract(XCTUnwrap(reader.entry("Media/clip ünïcode.mov")), to: out) { progressed = $0 }
        XCTAssertEqual(try Data(contentsOf: out), bytes)
        XCTAssertEqual(progressed, UInt64(bytes.count))
    }

    func testZipRoundTrip() throws { try roundTrip(zip64: false) }

    func testZip64RoundTrip() throws { try roundTrip(zip64: true) }

    func testZipWithoutCodecStoresAndNeedsCodecToInflate() throws {
        let url = folder.appendingPathComponent("plain.zip")
        let writer = try ZipWriter(url: url)
        let text = Data(String(repeating: "x", count: 500).utf8)
        try writer.add(path: "a.txt", data: text)
        try writer.finish()
        let reader = try ZipReader(url: url)
        XCTAssertEqual(reader.entries.first?.method, ZipMethod.store.rawValue)
        XCTAssertEqual(try reader.data(reader.entries[0]), text)

        let packed = folder.appendingPathComponent("packed.zip")
        let w2 = try ZipWriter(url: packed, codec: StubCodec())
        try w2.add(path: "a.txt", data: text)
        try w2.finish()
        XCTAssertThrowsError(try ZipReader(url: packed).data(ZipReader(url: packed).entries[0])) {
            XCTAssertEqual($0 as? ZipError, .needsCodec("a.txt"))
        }
    }

    func testZipFindsDamage() throws {
        let url = folder.appendingPathComponent("bad.zip")
        let writer = try ZipWriter(url: url)
        try writer.add(path: "a.txt", data: Data("hello there, this is a test".utf8))
        try writer.finish()
        var bytes = try Data(contentsOf: url)
        // Flip a byte of the stored data (after the 30-byte header and the 5-byte name).
        bytes[bytes.startIndex + 36] ^= 0xFF
        try bytes.write(to: url)
        let reader = try ZipReader(url: url)
        XCTAssertThrowsError(try reader.data(reader.entries[0])) {
            XCTAssertEqual($0 as? ZipError, .checksumMismatch("a.txt"))
        }
        let notZip = folder.appendingPathComponent("not.zip")
        try Data("just text, not a zip at all".utf8).write(to: notZip)
        XCTAssertThrowsError(try ZipReader(url: notZip)) { XCTAssertEqual($0 as? ZipError, .notAZip) }
    }

    func testZipRefusesUnsafeAndDuplicateNames() throws {
        for bad in ["../x", "/etc/passwd", "a/../../b", "a\\b", "", "C:/x", "a//b"] {
            XCTAssertFalse(ZipPath.isSafe(bad), bad)
        }
        XCTAssertTrue(ZipPath.isSafe("Media/a b.mov"))
        XCTAssertTrue(ZipPath.isSafe("LUTs/"))
        let writer = try ZipWriter(url: folder.appendingPathComponent("dupe.zip"))
        try writer.add(path: "a", data: Data())
        XCTAssertThrowsError(try writer.add(path: "a", data: Data())) {
            XCTAssertEqual($0 as? ZipError, .duplicateEntry("a"))
        }
        XCTAssertThrowsError(try writer.add(path: "../a", data: Data()))
    }

    // MARK: Archive

    private func sampleProject() -> (Project, video: MediaItem, sound: MediaItem, unused: MediaItem, picture: MediaItem) {
        var p = Project(name: "Trip")
        let video = MediaItem(name: "Beach", kind: .video, fileName: "v.mov", duration: Time(seconds: 60),
                              width: 1920, height: 1080, frameRate: .fps30, hasAudio: true)
        let sound = MediaItem(name: "Song", kind: .audio, fileName: "s.m4a", duration: Time(seconds: 100))
        let unused = MediaItem(name: "Spare", kind: .video, fileName: "u.mov", duration: Time(seconds: 10),
                               frameRate: .fps30)
        let picture = MediaItem(name: "Logo", kind: .image, fileName: "p.png", duration: .zero, width: 100, height: 100)
        p.media = [video, sound, unused, picture]
        let a = Clip(mediaID: video.id, start: .zero, duration: Time(seconds: 5), sourceStart: Time(seconds: 10))
        let b = Clip(mediaID: video.id, start: Time(seconds: 5), duration: Time(seconds: 5), sourceStart: Time(seconds: 30))
        var c = Clip(mediaID: picture.id, start: Time(seconds: 10), duration: Time(seconds: 2))
        c.transform = .identity
        var stab = a
        stab.stabilization = Stabilization(analysisID: UUID(), clipID: a.id,
                                           sourceRange: TimeRange(start: Time(seconds: 10), duration: Time(seconds: 5)))
        let s = Clip(mediaID: sound.id, start: .zero, duration: Time(seconds: 20), sourceStart: .zero)
        p.tracks = [Track(kind: .video, name: "V1", clips: [stab, b, c]), Track(kind: .audio, name: "A1", clips: [s])]
        p.sourceMarks = [SourceMarks(mediaID: video.id, inPoint: Time(seconds: 12), outPoint: Time(seconds: 50)),
                         SourceMarks(mediaID: unused.id, inPoint: Time(seconds: 1))]
        return (p, video, sound, unused, picture)
    }

    func testUsedRangesCoverEveryClipWithHandles() {
        let (p, video, sound, unused, picture) = sampleProject()
        let ranges = p.usedMediaRanges(handle: Time(seconds: 1))
        // 10…15 and 30…35, one stretch covering both, a second either side.
        XCTAssertEqual(ranges[video.id], TimeRange(start: Time(seconds: 9), end: Time(seconds: 36)))
        // From the file's start: the handle can't go before it.
        XCTAssertEqual(ranges[sound.id], TimeRange(start: .zero, end: Time(seconds: 21)))
        XCTAssertNil(ranges[unused.id])
        XCTAssertNil(ranges[picture.id])
        // A handle that reaches past both ends: the whole file, so nothing to trim.
        XCTAssertNil(p.usedMediaRanges(handle: Time(seconds: 200))[video.id])
    }

    func testUsedRangesIncludeNestedSequencesAndFreezeFrames() {
        var (p, video, _, unused, _) = sampleProject()
        var frozen = Clip(mediaID: unused.id, start: .zero, duration: Time(seconds: 3), sourceStart: Time(seconds: 4))
        frozen.freeze = true
        p.nested = [NestedSequence(name: "Inner", tracks: [Track(kind: .video, name: "V", clips: [frozen])])]
        let ranges = p.usedMediaRanges(handle: .zero)
        XCTAssertEqual(ranges[unused.id]?.start, Time(seconds: 4))
        XCTAssertEqual(ranges[unused.id]?.duration, FrameRate.fps30.frame)
        XCTAssertTrue(p.mediaUsedAnywhere.contains(unused.id))
        XCTAssertNotNil(ranges[video.id])
    }

    func testTrimmingKeepsTheSameFramesOnScreen() throws {
        let (p, video, sound, unused, picture) = sampleProject()
        let ranges = p.usedMediaRanges(handle: Time(seconds: 1))
        let trims = ranges.mapValues { MediaTrim(range: $0, fileName: "t-" + UUID().uuidString + ".mov") }
        let t = p.trimmingMedia(trims)
        XCTAssertNil(t.mediaItem(unused.id), "unused media is left out")
        XCTAssertEqual(t.sourceMarks.map(\.mediaID), [video.id])
        XCTAssertEqual(t.mediaItem(picture.id)?.fileName, "p.png")
        let v = try XCTUnwrap(t.mediaItem(video.id))
        XCTAssertEqual(v.duration, Time(seconds: 27))
        XCTAssertEqual(v.fileName, trims[video.id]?.fileName)
        XCTAssertEqual(t.mediaItem(sound.id)?.duration, Time(seconds: 21))
        // Each clip shows the same moment of the original: new source time + offset = old source time.
        for (old, new) in zip(p.tracks.flatMap(\.clips), t.tracks.flatMap(\.clips)) {
            let offset = ranges[old.mediaID]?.start ?? .zero
            XCTAssertEqual(new.sourceStart + offset, old.sourceStart)
            XCTAssertGreaterThanOrEqual(new.sourceStart, .zero)
            if let item = t.mediaItem(new.mediaID), item.duration > .zero {
                XCTAssertLessThanOrEqual(new.sourceRange.end, item.duration)
            }
        }
        XCTAssertEqual(t.tracks[0].clips[0].stabilization?.sourceRange.start, Time(seconds: 1))
        XCTAssertEqual(t.sourceMarks[0].inPoint, Time(seconds: 3))
        // The out mark was past the kept part: held at its end.
        XCTAssertEqual(t.sourceMarks[0].outPoint, Time(seconds: 27))
        XCTAssertEqual(t.problems(), [])
    }

    func testTrimRebasesNestedAnimationAndCensorsToTheKeptFile() throws {
        var (p, video, sound, _, _) = sampleProject()
        var clip = p.tracks[0].clips[0]
        let keys = [Keyframe(time: Time(seconds: 8), value: 0.25),
                    Keyframe(time: Time(seconds: 13), value: 0.75)]
        clip.color.keyframes[.exposure] = keys
        clip.color.lut = .builtIn(.tealOrange)
        clip.color.lut?.intensityKeyframes = keys
        clip.keyframes.opacity = keys
        p.tracks[0].clips[0] = clip
        p.nested = [NestedSequence(name: "Inner", tracks: [Track(kind: .video, name: "V", clips: [clip])])]
        func mute(_ start: Double) -> WordCensor {
            WordCensor(source: TimeRange(start: Time(seconds: start), duration: Time(seconds: 1)),
                       stream: 0, sound: .mute, pitch: 440, level: 0.5)
        }
        p.tracks[1].clips[0].sourceStart = Time(seconds: 2)
        p.tracks[1].clips[0].censors = [mute(0), mute(1.5), mute(8), mute(21.5), mute(23)]
        let trimmed = p.trimmingMedia([
            video.id: MediaTrim(range: TimeRange(start: Time(seconds: 9), end: Time(seconds: 36)), fileName: "v.mov"),
            sound.id: MediaTrim(range: TimeRange(start: Time(seconds: 2), end: Time(seconds: 22)), fileName: "s.m4a")
        ])
        for copy in [trimmed.tracks[0].clips[0], trimmed.nested[0].tracks[0].clips[0]] {
            let times = [Time(seconds: -1), Time(seconds: 4)]
            XCTAssertEqual(copy.keyframes.opacity.map(\.time), times)
            XCTAssertEqual(copy.color.lut?.intensityKeyframes.map(\.time), times)
            XCTAssertEqual(copy.color.at(copy.sourceStart).exposure, clip.color.at(clip.sourceStart).exposure)
        }
        let edits = try XCTUnwrap(trimmed.tracks[1].clips[0].censors)
        XCTAssertEqual(edits.map(\.source), [TimeRange(start: .zero, duration: Time(seconds: 0.5)),
            mute(6).source, TimeRange(start: Time(seconds: 19.5), duration: Time(seconds: 0.5))])
    }

    func testArchivePreservesClearedSpeakersAcrossBothTrimEdges() throws {
        var words = [TranscriptWord(text: "left", start: Time(seconds: 1), duration: Time(seconds: 2)),
                     TranscriptWord(text: "right", start: Time(seconds: 4), duration: Time(seconds: 2))]
        for i in words.indices { words[i].speakerCleared = true }
        let original = Transcript(mediaID: UUID(), locale: "en", words: words)
        let cut = original.trimmed(to: TimeRange(start: Time(seconds: 2), end: Time(seconds: 5)))
        let saved = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(cut))
        XCTAssertEqual(saved.words.map(\.start), [.zero, Time(seconds: 2)])
        XCTAssertEqual(saved.words.map(\.duration), [Time(seconds: 1), Time(seconds: 1)])
        XCTAssertEqual(saved.words.map(\.speakerCleared), [true, true])
    }

    func testTranscriptAndAnalysisTrimmed() throws {
        let id = UUID()
        let transcript = Transcript(mediaID: id, locale: "en-US", words: [
            TranscriptWord(text: "one", start: Time(seconds: 1), duration: Time(seconds: 1)),
            TranscriptWord(text: "two", start: Time(seconds: 9.5), duration: Time(seconds: 1)),
            TranscriptWord(text: "three", start: Time(seconds: 12), duration: Time(seconds: 1)),
            TranscriptWord(text: "four", start: Time(seconds: 25), duration: Time(seconds: 1)),
        ])
        let range = TimeRange(start: Time(seconds: 10), end: Time(seconds: 20))
        let cut = transcript.trimmed(to: range)
        XCTAssertEqual(cut.words.map(\.text), ["two", "three"])
        XCTAssertEqual(cut.words[0].start, .zero)
        XCTAssertEqual(cut.words[0].duration, Time(seconds: 0.5))
        XCTAssertEqual(cut.words[1].start, Time(seconds: 2))

        let times = (0..<30).map { Time(seconds: Double($0)) }
        let steps = times.map { _ in CameraPose(x: 0.1) }
        let analysis = MotionAnalysis(mediaID: id, sourceRange: TimeRange(start: .zero, end: Time(seconds: 29)),
                                      aspect: 16.0 / 9, times: times, steps: steps)
        let a = try XCTUnwrap(analysis.trimmed(to: range))
        XCTAssertEqual(a.times.first, .zero)
        XCTAssertEqual(a.times.last, Time(seconds: 10))
        XCTAssertEqual(a.steps.first, CameraPose())
        XCTAssertEqual(a.steps[1], CameraPose(x: 0.1))
        XCTAssertEqual(a.sourceRange, TimeRange(start: .zero, duration: Time(seconds: 10)))
        XCTAssertNil(analysis.trimmed(to: TimeRange(start: Time(seconds: 40), duration: Time(seconds: 1))))
    }

    func testManifestRoundTripAndChecks() throws {
        let (p, video, _, _, _) = sampleProject()
        let manifest = ArchiveManifest(created: Date(timeIntervalSince1970: 1_800_000_000), creator: "Test",
                                       project: p, mediaMode: .trimmed, handle: Time(seconds: 1),
                                       media: [ArchivedMedia(mediaID: video.id, fileName: "x.mov", originalFileName: "v.mov",
                                                             sourceOffset: Time(seconds: 9), duration: Time(seconds: 27),
                                                             byteCount: 1234)])
        let data = try manifest.encoded()
        XCTAssertEqual(try ArchiveManifest.decode(data), manifest)
        XCTAssertEqual(manifest.totalMediaBytes, 1234)
        // Plain JSON another app can read: ISO dates, flicks as whole numbers.
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"kind\" : \"destinova.project-archive\""))
        XCTAssertTrue(text.contains("2027-01-15T08:00:00Z"))

        XCTAssertThrowsError(try ArchiveManifest.decode(Data("{\"format\":1,\"kind\":\"other\"}".utf8))) {
            XCTAssertEqual($0 as? ArchiveManifest.Failure, .notAnArchive)
        }
        let newer = Data("{\"format\":99,\"kind\":\"destinova.project-archive\"}".utf8)
        XCTAssertThrowsError(try ArchiveManifest.decode(newer)) {
            XCTAssertEqual($0 as? ArchiveManifest.Failure, .newerFormat(99))
        }
    }

    func testWhatAnArchiveIncludes() {
        XCTAssertTrue(ProjectArchive.includes("thumbnail.jpg"))
        XCTAssertTrue(ProjectArchive.includes("LUTs/index.json"))
        XCTAssertTrue(ProjectArchive.includes("Transcripts/abc.json"))
        XCTAssertTrue(ProjectArchive.includes("Analysis/abc.motion"))
        for no in ["summary.json", "removed-media.json", "Waveforms/a.wave", "Cache/Reversed/a.mov",
                   "Versions/index.json", "LUTs/.DS_Store", "Media/a.mov", "../LUTs/a"] {
            XCTAssertFalse(ProjectArchive.includes(no), no)
        }
        XCTAssertEqual(ProjectArchive.fileName(for: "Trip: day 1/2"), "Trip day 1 2.destinova")
        XCTAssertEqual(ProjectArchive.fileName(for: "  "), "Project.destinova")
    }

    func testImportGivesANewIDAndUnlinksMissingFiles() {
        let (p, video, sound, _, picture) = sampleProject()
        let newID = UUID()
        let (imported, unlinked) = ProjectArchive.prepareImport(p, newID: newID, present: ["v.mov", "p.png"])
        XCTAssertEqual(imported.id, newID)
        XCTAssertEqual(imported.name, p.name)
        XCTAssertEqual(Set(unlinked.map(\.id)), Set([sound.id, p.media[2].id]))
        XCTAssertEqual(imported.mediaItem(sound.id)?.fileName, "")
        XCTAssertEqual(imported.mediaItem(video.id)?.fileName, "v.mov")
        XCTAssertEqual(imported.mediaItem(picture.id)?.fileName, "p.png")
        XCTAssertEqual(Set(imported.unlinkedMedia.map(\.id)), Set(unlinked.map(\.id)))
    }

    // MARK: Versions

    private func version(_ kind: VersionKind, _ name: String = "v", at seconds: TimeInterval,
                         fingerprint: String = "f") -> ProjectVersion {
        ProjectVersion(name: name, kind: kind, created: Date(timeIntervalSince1970: seconds), project: Project(name: "P"),
                       byteCount: 10, fingerprint: fingerprint)
    }

    func testVersionsArePrunedOldestFirstAndNamedOnesKept() {
        var index = VersionIndex()
        let named = version(.manual, "Rough cut", at: 0)
        index.add(named)
        var pruned: [ProjectVersion] = []
        for i in 1...60 {
            pruned += index.add(version(i % 7 == 0 ? .beforeOperation : .automatic, at: TimeInterval(i * 60)),
                                limit: VersionIndex.automaticLimit)
        }
        XCTAssertEqual(index.versions.count, 51)
        XCTAssertEqual(pruned.count, 10)
        XCTAssertTrue(index.versions.contains(named), "a named version is never pruned")
        // The ten oldest went.
        XCTAssertEqual(Set(pruned.map(\.created.timeIntervalSince1970)), Set((1...10).map { TimeInterval($0 * 60) }))
        // Newest first.
        XCTAssertEqual(index.versions.first?.created.timeIntervalSince1970, 3600)
        XCTAssertEqual(index.versions.last, named)

        // By age: older than an hour goes, even under the limit.
        let gone = index.prune(limit: 50, maxAge: 1800, now: Date(timeIntervalSince1970: 3600))
        XCTAssertTrue(gone.allSatisfy { $0.created.timeIntervalSince1970 < 1800 })
        XCTAssertTrue(index.versions.contains(named))
        XCTAssertEqual(index.versions.filter { !$0.isPinned }.count, 31)
    }

    func testVersionAddedOutOfOrderKeepsDateOrder() {
        var index = VersionIndex()
        index.add(version(.automatic, at: 100))
        index.add(version(.automatic, at: 300))
        index.add(version(.automatic, at: 200))
        XCTAssertEqual(index.versions.map(\.created.timeIntervalSince1970), [300, 200, 100])
    }

    func testVersionNames() {
        var index = VersionIndex()
        XCTAssertEqual(index.manualName("  "), "Version 1")
        index.add(version(.manual, index.manualName("Rough cut"), at: 1))
        XCTAssertEqual(index.manualName(" Rough cut "), "Rough cut 2")
        index.add(version(.manual, index.manualName("Rough cut"), at: 2))
        XCTAssertEqual(index.manualName("Rough cut"), "Rough cut 3")
        XCTAssertEqual(index.manualName(""), "Version 3")
        index.add(version(.manual, "Version 3", at: 3))
        XCTAssertEqual(index.manualName(""), "Version 4")
        XCTAssertEqual(VersionIndex.beforeName("Nest"), "Before Nest")
        XCTAssertEqual(VersionIndex.beforeName(" "), "Before a change")

        let auto = version(.automatic, VersionIndex.automaticName, at: 4)
        index.add(auto)
        XCTAssertTrue(index.rename(auto.id, to: "Rough cut"))
        XCTAssertEqual(index.version(auto.id)?.name, "Rough cut 3")
        XCTAssertEqual(index.version(auto.id)?.kind, .manual)
        XCTAssertFalse(index.rename(auto.id, to: "   "))
    }

    func testAutomaticVersionTiming() {
        var index = VersionIndex()
        let t0 = Date(timeIntervalSince1970: 10_000)
        XCTAssertTrue(index.automaticIsDue(now: t0))
        index.add(version(.automatic, at: 10_000, fingerprint: "abc"))
        XCTAssertFalse(index.automaticIsDue(now: t0.addingTimeInterval(60)))
        XCTAssertTrue(index.automaticIsDue(now: t0.addingTimeInterval(VersionIndex.automaticInterval)))
        XCTAssertTrue(index.isUnchanged(fingerprint: "abc"))
        XCTAssertFalse(index.isUnchanged(fingerprint: "abd"))
        XCTAssertEqual(VersionIndex.fingerprint(Data()), "cbf29ce484222325")
        XCTAssertNotEqual(VersionIndex.fingerprint(Data("a".utf8)), VersionIndex.fingerprint(Data("b".utf8)))
    }

    func testVersionIndexFileRoundTrip() throws {
        var index = VersionIndex()
        index.add(version(.manual, "A", at: 1_800_000_000))
        index.add(version(.beforeOperation, "Before Nest", at: 1_800_000_100))
        let back = try VersionIndex.decode(index.encoded())
        XCTAssertEqual(back, index)
        XCTAssertThrowsError(try VersionIndex.decode(Data("{\"format\":9,\"versions\":[]}".utf8)))
    }

    // MARK: Recovery

    func testFileHealthAndNewestReadableVersion() throws {
        let p = Project(name: "Good")
        let good = try ProjectFile.encode(p)
        XCTAssertEqual(ProjectFileHealth.check(good), .good)
        XCTAssertEqual(ProjectFileHealth.check(nil), .missing)
        XCTAssertEqual(ProjectFileHealth.check(Data()), .damaged)
        XCTAssertEqual(ProjectFileHealth.check(good.prefix(good.count / 2)), .damaged)
        var newer = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        newer["format"] = 99
        XCTAssertEqual(ProjectFileHealth.check(try JSONSerialization.data(withJSONObject: newer)), .newerFormat(99))
        XCTAssertFalse(ProjectFileHealth.newerFormat(99).needsRecovery)
        XCTAssertTrue(ProjectFileHealth.damaged.needsRecovery)

        var index = VersionIndex()
        let broken = version(.automatic, at: 300), fine = version(.automatic, at: 200), older = version(.manual, at: 100)
        index.add(broken); index.add(fine); index.add(older)
        let files: [UUID: Data] = [broken.id: Data("{".utf8), fine.id: good, older.id: good]
        let found = try XCTUnwrap(index.newestReadable { files[$0.id] })
        XCTAssertEqual(found.version, fine)
        XCTAssertEqual(found.project, p)
        XCTAssertNil(VersionIndex().newestReadable { _ in good })
    }
}

/// Stands in for real deflate on Linux: run-length coding (count, byte), reversible and smaller for repeated bytes,
/// which is all the method and checksum tests need.
private struct StubCodec: ZipDeflateCodec {
    func deflate(_ data: Data) throws -> Data {
        var out = Data()
        var i = data.startIndex
        while i < data.endIndex {
            let b = data[i]
            var n = 1
            while i + n < data.endIndex, data[i + n] == b, n < 255 { n += 1 }
            out.append(UInt8(n)); out.append(b)
            i += n
        }
        return out
    }

    func inflate(_ data: Data, uncompressedSize: Int) throws -> Data {
        var out = Data()
        var i = data.startIndex
        while i + 1 < data.endIndex {
            out.append(contentsOf: [UInt8](repeating: data[i + 1], count: Int(data[i])))
            i += 2
        }
        return out
    }
}
