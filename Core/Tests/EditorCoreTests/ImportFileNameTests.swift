import XCTest
@testable import EditorCore

final class ImportFileNameTests: XCTestCase {
    func testLiteralPathsAndURIComponentsAreDistinct() {
        let cases: [(String, String?)] = [
            ("", nil), ("/", nil), ("file://localhost", nil), ("file:///share/..", nil),
            (#"C:\Rushes\Audio\Take %20 #3.wav"#, "Take %20 #3.wav"),
            (#"C:/Rushes/Audio/Interview #1.wav"#, "Interview #1.wav"),
            (#"\\recorder\Reel 1\Audio\A%23B.wav"#, "A%23B.wav"),
            ("//recorder/Reel 1/Audio/A # 12.wav", "A # 12.wav"),
            (#"..\Media\B#3.MOV"#, "B#3.MOV"),
            ("/Users/Me/Cut 2?final#1 %20.mov", "Cut 2?final#1 %20.mov"),
            ("Take #3?.mov", "Take #3?.mov"),
            ("Media/Café%20%26%20Co.mov", "Café & Co.mov"),
            ("Media/Take%20%2520.mov", "Take %20.mov"),
            ("Media/A%20take.mov?rev=3#clip", "A take.mov"),
            ("A%20take.mov?from=/media/other.mov", "A take.mov"),
            ("Media/Take%23%3F.mov#part/3", "Take#?.mov"),
            ("file:///Volumes/My Media/A%20take.mov?rev=3#clip", "A take.mov"),
            ("file:///Volumes/My Media/A%2520take.mov", "A%20take.mov"),
            (#"/Volumes/Data/left\right.wav"#, #"left\right.wav"#),
            ("Media/100%.mov", "100%.mov"),
            ("Media/A%2FB.mov", "A%2FB.mov"),
            ("Media/A%5CB.mov", "A%5CB.mov"),
            ("Media/A%252FB.mov", "A%2FB.mov"),
            ("Media/A%00B.mov", nil),
            ("file:///Volumes/Media/Footage+1%20%23A.mov?revision=1#cut", "Footage+1 #A.mov"),
            ("file://localhost/Volumes/Media/Take%20%2520.mov", "Take %20.mov"),
            ("file://host/share/%F0%9F%93%B7%20Cam.mov", "📷 Cam.mov"),
            ("file:///C:/Footage/Clip%3F1%23B%25.mov", "Clip?1#B%.mov"),
            ("FILE:/C:/Footage/A%20cam.mov", "A cam.mov"),
            ("https://host.example/videos/A%20cam.mov?token=x#part", "A cam.mov")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(ImportedMedia.fileName(in: input), expected, input)
        }
    }

    func testBothXMLFormatsRoundTripDuplicateAndEscapedNamesAtFractionalRates() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .ntsc60, .fps25] {
            var project = Project(name: "A & B")
            project.settings.frameRate = rate
            let names = ["A & B #1", "A & B #1", "Café + 20% 🐈", "Literal %20", "Literal %2F"]
            for (n, name) in names.enumerated() {
                let item = MediaItem(name: name, kind: .video, fileName: "id-\(n).mov",
                                     duration: rate.time(ofFrame: 61), width: 1920, height: 1080, frameRate: rate)
                project.media.append(item)
                _ = try project.insert(media: item.id, inTrack: project.videoTracks[0].id,
                                       at: rate.time(ofFrame: Int64(n * 61)))
            }
            for format in [ExchangeFormat.fcpxml, .xmeml] {
                for base in [nil, URL(fileURLWithPath: "/Volumes/Media & Clips", isDirectory: true)] {
                    let output = ExchangeExporter.export(project, format: format, options: .init(mediaBaseURL: base))
                    let imported = try ProjectImporter.importProject(data: output.data, fileName: output.fileName)
                    XCTAssertEqual(imported.media.map(\.originalFileName), output.media.map(\.exportedName))
                    XCTAssertEqual(Set(imported.media.map(\.originalFileName)).count, names.count)
                    XCTAssertEqual(imported.project.settings.frameRate, rate)
                    XCTAssertEqual(imported.project.duration, project.duration)
                    XCTAssertEqual(imported.project.videoTracks[0].clips.map(\.start), project.videoTracks[0].clips.map(\.start))
                    XCTAssertTrue(imported.project.media.allSatisfy { $0.fileName.isEmpty })
                }
            }
        }
    }
}
