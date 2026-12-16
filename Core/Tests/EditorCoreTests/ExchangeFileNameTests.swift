import Foundation
import XCTest
@testable import EditorCore

final class ExchangeFileNameTests: XCTestCase {
    private func timeline(_ names: [String], title: String = "Export") throws -> Project {
        var p = Project(name: title)
        p.settings.frameRate = .ntsc30
        let duration = p.settings.frameRate.time(ofFrame: 60)
        for (i, label) in names.enumerated() {
            let item = MediaItem(name: label, kind: .video, fileName: "file-\(i).mov", duration: duration,
                                 width: 1280, height: 720, frameRate: p.settings.frameRate)
            p.media.append(item)
            try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: p.duration)
        }
        return p
    }

    func testPreferredFileNamesPreserveIDsLabelsAndOneLayerOfEscaping() throws {
        let p = try timeline(["Host & guest", "Original", "A / B"], title: "Edit: 100%")
        let preferred = [p.media[0].id: "Café + %20 #1 & %2F.MOV", p.media[1].id: " \n ", UUID(): "Ignore"]
        let expected = ["Café + %20 #1 & %2F.mov", "Original.mov", "A - B.mov"]
        for base in [nil, URL(fileURLWithPath: "/Volumes/Show #1 & 2", isDirectory: true)] {
            let options = ExchangeOptions(mediaBaseURL: base, exportedNames: preferred)
            for format in ExchangeFormat.allCases {
                let out = ExchangeExporter.export(p, format: format, options: options)
                XCTAssertEqual(out.media.map(\.mediaID), p.media.map(\.id))
                XCTAssertEqual(out.media.map(\.projectFileName), p.media.map(\.fileName))
                XCTAssertEqual(out.media.map(\.exportedName), expected)
                XCTAssertEqual(out.fileName, "Edit- 100%." + format.fileExtension)
                if format == .edl {
                    XCTAssertTrue(out.text.contains("* SOURCE FILE: " + expected[0]))
                    XCTAssertTrue(out.text.contains("* FROM CLIP NAME: Host & guest"))
                } else {
                    XCTAssertTrue(out.text.contains("Host &amp; guest"))
                    XCTAssertTrue(out.text.contains("Edit: 100%"))
                    XCTAssertTrue(out.text.contains("%2520"))
                    XCTAssertTrue(out.text.contains("%252F"))
                    let back = try ProjectImporter.importProject(data: out.data, fileName: out.fileName)
                    XCTAssertEqual(back.media.map(\.originalFileName), expected)
                    XCTAssertEqual(back.project.duration, p.duration)
                }
            }
        }
    }

    func testCaseAndCanonicalDuplicatesLeaveRealNumberedNamesAlone() throws {
        let p = try timeline(["Talk", "talk", "Talk 2", "Café", "CAFE\u{301}", "Café 2", "Straße", "STRASSE",
                              "COM¹", "lpt9.Other", "Nul.mov", ".\u{301}Hidden", "     ", "Take. "], title: "Aux. ")
        let out = ExchangeExporter.export(p, format: .fcpxml)
        XCTAssertEqual(out.fileName, "_Aux.fcpxml")
        XCTAssertEqual(out.media.map(\.exportedName), [
            "Talk.mov", "talk 3.mov", "Talk 2.mov", "Café.mov", "CAFÉ 3.mov", "Café 2.mov", "Straße.mov",
            "STRASSE 2.mov", "_COM¹.mov", "_lpt9.Other.mov", "_Nul.mov", "Hidden.mov", "Media.mov", "Take.mov"
        ])
        XCTAssertEqual(ExchangeExporter.export(p, format: .xmeml).media, out.media)
    }

    func testLargeComposedAndDecomposedNamesExtractToTheReferencedFiles() throws {
        let title = String(repeating: "🎬", count: 72)
        let label = String(repeating: "é", count: 112)
        let p = try timeline([title, title, label, label.decomposedStringWithCanonicalMapping,
                              "x" + String(repeating: "\u{301}", count: 300)], title: title)
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        var sources: [UUID: URL] = [:]
        for (i, item) in p.media.enumerated() {
            let url = root.appendingPathComponent(item.fileName)
            try Data([UInt8(i)]).write(to: url)
            sources[item.id] = url
        }
        for format in [ExchangeFormat.xmeml, .fcpxml] {
            let out = ExchangeExporter.export(p, format: format)
            for name in [out.fileName] + out.media.map(\.exportedName) {
                XCTAssertLessThanOrEqual(name.utf8.count, 255)
                XCTAssertLessThanOrEqual(name.decomposedStringWithCanonicalMapping.utf8.count, 255)
            }
            XCTAssertTrue(out.media.allSatisfy { $0.exportedName.hasSuffix(".mov") })
            let folder = try ExchangePackage.writeFolder(out, files: sources, in: root)
            let written = try Data(contentsOf: folder.appendingPathComponent(out.fileName))
            let imported = try ProjectImporter.importProject(data: written, fileName: out.fileName)
            XCTAssertEqual(imported.media.map(\.originalFileName), out.media.map(\.exportedName))
            for (i, media) in imported.media.enumerated() {
                let file = folder.appendingPathComponent("Media").appendingPathComponent(media.originalFileName)
                XCTAssertEqual(try Data(contentsOf: file), Data([UInt8(i)]))
            }
        }
    }

    func testOneFrameRetimeWarnsOnlyWhenPremiereRoundsTheSourceStart() throws {
        for reverse in [false, true] {
            for start in [false, true] {
                var p = Project(name: "Split edit")
                let rate = FrameRate.ntsc30
                p.settings.frameRate = rate
                var game = MediaItem(name: "Interview", kind: .video, fileName: "take.mov",
                                     duration: rate.time(ofFrame: 120), frameRate: rate, hasAudio: true)
                game.audioStreams = [.init(index: 0, trackID: 11, channels: 2), .init(index: 1, trackID: 22, channels: 1)]
                p.media = [game]
                let video = try p.insert(media: game.id, inTrack: p.videoTracks[0].id, at: .zero, streams: .separate)
                try p.setSpeed(video.id, 0.5)
                try p.setReversed(video.id, reverse)
                let mic = try XCTUnwrap(p.audioTracks.last?.clips.first)
                let cut = try p.trimEdgeAlone(mic.id, atStart: start, to: start ? rate.frame : mic.end - rate.frame)
                for format in [ExchangeFormat.xmeml, .fcpxml] {
                    let out = ExchangeExporter.export(p, format: format)
                    let rounded = format == .xmeml && start != reverse
                    XCTAssertEqual(out.warnings.filter { $0.contains("whole frames") }.count, rounded ? 1 : 0)
                    let back = try ProjectImporter.importProject(data: out.data, fileName: out.fileName).project
                    let sounds = back.audioTracks.flatMap(\.clips)
                    XCTAssertEqual(sounds.map(\.audioStreamIndex).sorted(), [0, 1])
                    let second = try XCTUnwrap(sounds.first { $0.audioStreamIndex == 1 })
                    XCTAssertEqual(second.range, cut.range)
                    XCTAssertEqual(second.sourceStart, rounded ? rate.snap(cut.sourceStart) : cut.sourceStart)
                    XCTAssertEqual(second.reversed, reverse)
                    XCTAssertEqual(second.speed, 0.5)
                }
            }
        }
    }
}
