import EditorCore
import XCTest
@testable import Editor

final class ProjectListTests: XCTestCase {
    func testInlineSortUsesCoreRulesAndSearchFindsSubclips() throws {
        var project = Project(name: "Order")
        let a = MediaItem(name: "Take 12", kind: .video, fileName: "a.mov", duration: Time(seconds: 8),
                          width: 1080, height: 1920, frameRate: .ntsc24)
        let b = MediaItem(name: "Take 2", kind: .video, fileName: "b.mov", duration: Time(seconds: 2),
                          width: 3840, height: 2160, frameRate: .fps60)
        let c = MediaItem(name: "Song", kind: .audio, fileName: "c.wav", duration: Time(seconds: 9))
        project.media = [a, b, c]
        _ = try project.insert(media: a.id, inTrack: project.videoTracks[0].id, at: .zero)
        let excerpt = try project.makeSubclip(of: b.id, name: "Take 2 cut")
        let index = ProjectMediaIndex(project)
        var options = ProjectListOptions()
        XCTAssertEqual(options.items(in: index, query: nil).map(\.id), [a.id, b.id, c.id])
        XCTAssertTrue(options.items(in: index, query: "take").contains { $0.id == excerpt })
        for key in ProjectListOptions.keys {
            options.choose(key, searching: false)
            let first = try XCTUnwrap(options.sort)
            for direction in [first.ascending, !first.ascending] {
                XCTAssertEqual(options.sort, MediaSort(key, ascending: direction))
                for query: String? in [nil, "take"] {
                    let expected = project.panelItems(matching: options.filter(query: query),
                                                      sortedBy: MediaSort(key, ascending: direction))
                    XCTAssertEqual(options.items(in: index, query: query), expected)
                }
                options.choose(key, searching: false)
            }
        }
        options.category = .video
        options.usage = .unused
        XCTAssertEqual(options.items(in: index, query: nil).map(\.id), [b.id])
        options.usage = .used
        XCTAssertEqual(options.items(in: index, query: "take").map(\.id), [a.id])
        XCTAssertEqual(ProjectListColumns.value(.resolution, item: index.items[0], duration: ""), "1080×1920")
        XCTAssertEqual(ProjectListColumns.value(.frameRate, item: index.items[2], duration: ""), "—")
    }

    func testHeaderNeverTakesSpaceFromShortStacksOrCrowdsSourceTargets() {
        for width in 141...1366 {
            for source in [true, false] {
                let size = CGSize(width: width, height: 136)
                let columns = ProjectListColumns(size: size, source: source, largeText: false)
                let slots = columns.fields.map(ProjectListColumns.width)
                XCTAssertTrue(slots.allSatisfy { $0 >= 44 })
                if !slots.isEmpty {
                    XCTAssertGreaterThanOrEqual(size.width - columns.actions - 12 - slots.reduce(0, +), 160)
                }
                if width >= 584 { XCTAssertEqual(columns.fields.count, 4) }
                XCTAssertTrue(ProjectListColumns(size: CGSize(width: width, height: 135),
                                                 source: source, largeText: false).fields.isEmpty)
                XCTAssertTrue(ProjectListColumns(size: size, source: source, largeText: true).fields.isEmpty)
            }
        }
    }
}
