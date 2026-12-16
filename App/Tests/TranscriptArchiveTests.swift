import EditorCore
import XCTest
@testable import Editor

final class TranscriptArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("Source") }
    private var words: URL { source.appendingPathComponent("Transcripts") }
    private var output: URL { root.appendingPathComponent("Review.destinova") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: words, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func transcript(_ id: UUID) -> Transcript {
        let word = TranscriptWord(text: "Secret", start: .zero, duration: Time(seconds: 0.5), speaker: 0)
        return Transcript(mediaID: id, locale: "en", words: [word], speakers: ["Guest"])
    }

    func testOnlyActiveWordsTravelWithCustomSoundAndGraphic() async throws {
        var project = Project(name: "Interview")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "voice.m4a", duration: Time(seconds: 2), hasAudio: true)
        project.media = [item]
        let audio = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let lines = [item.id: transcript(item.id)]
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(lines, cleanup: rules).first)
        let pcm = WordCensor.encode([0, 0.5, -0.3], reverse: false)
        try project.autoCensor(lines, choices: [hit.id: .custom], cleanup: rules, pitch: 880, level: 1,
                               replacements: [hit.id: [0: pcm]])
        var title = TitleContent(text: "Intermission")
        title.fontName = "HelveticaNeue-Bold"
        let graphic = try project.insertGraphic(GraphicContent(shapes: [GraphicShape(kind: .rectangle)]),
                                                title: title, inTrack: project.videoTracks[0].id, at: .zero)
        let active = try StoredTranscript(transcript(item.id), streams: [0], confirmed: true, source: item.fileName)
        let bytes = try active.encoded()
        let name = item.id.uuidString + ".json"
        try bytes.write(to: words.appendingPathComponent(name.lowercased()))
        let nested = words.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for path in ["rejected.json", "private.bak", "old.JSON", "Backups/" + name, UUID().uuidString + ".json"] {
            try bytes.write(to: words.appendingPathComponent(path))
        }
        let archive = try await ProjectArchiver.export(project, from: source, to: output, options: ArchiveOptions(media: .none))
        let reader = try ZipReader(url: archive.url, codec: CompressionZipCodec())
        XCTAssertEqual(reader.entries.map(\.path).filter { $0.hasPrefix("Transcripts/") }, ["Transcripts/" + name])
        let result = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: root)
        let folder = root.appendingPathComponent(result.projectID.uuidString)
        XCTAssertTrue(result.notes.contains { $0.contains("Recording approvals") })
        let copy = try ProjectFile.decode(Data(contentsOf: folder.appendingPathComponent("project.json")))
        XCTAssertEqual(copy.clip(audio.id)?.censors?.map(\.replacement), [pcm])
        XCTAssertEqual(copy.clip(graphic.id)?.graphic, graphic.graphic)
        XCTAssertEqual(copy.clip(graphic.id)?.title?.fontName, title.fontName)
        let record = try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf:
            folder.appendingPathComponent("Transcripts/" + name)))
        XCTAssertEqual(record.value, active.value)
        XCTAssertEqual(record.source, "")
        XCTAssertEqual(record.streams, [0])
        XCTAssertTrue(record.confirmed)
    }

    func testOldArchiveNormalizesUUIDCaseAndIgnoresAbsentMediaAndBackups() throws {
        var project = Project(name: "Old")
        let item = MediaItem(name: "A", kind: .audio, fileName: "", duration: Time(seconds: 1), hasAudio: true)
        project.media = [item]
        let manifest = ArchiveManifest(creator: "Studio", project: project, mediaMode: .none, media: [])
        let writer = try ZipWriter(url: output, codec: CompressionZipCodec())
        try writer.add(path: ProjectArchive.manifestPath, data: manifest.encoded())
        try writer.add(path: ProjectArchive.projectPath, data: ProjectFile.encode(project))
        let name = item.id.uuidString + ".json"
        try writer.add(path: "Transcripts/" + name.lowercased(), data: JSONEncoder().encode(transcript(item.id)))
        let missing = UUID()
        try writer.add(path: "Transcripts/" + missing.uuidString + ".json", data: JSONEncoder().encode(transcript(missing)))
        try writer.add(path: "Transcripts/old.json", data: Data([7]))
        try writer.finish()
        let result = try ProjectArchiver.unpack(output, intoProjectsFolder: root)
        let folder = root.appendingPathComponent(result.projectID.uuidString + "/Transcripts")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [name])
        let record = try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf: folder.appendingPathComponent(name)))
        XCTAssertEqual(record.value, transcript(item.id))
        XCTAssertNil(record.streams)
        XCTAssertFalse(record.confirmed)
    }
}
