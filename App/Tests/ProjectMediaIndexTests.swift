import EditorCore
import XCTest
@testable import Editor

final class ProjectMediaIndexTests: XCTestCase {
    func testIndexMatchesSmartBinSearchAcrossFoldersAndRebuildsAfterEdit() throws {
        var project = Project(name: "Search")
        let source = MediaItem(name: "Take 2", kind: .video, fileName: "2.mov", duration: Time(seconds: 10),
                               width: 1920, height: 1080, frameRate: .fps30, hasAudio: true)
        let other = MediaItem(name: "Take 12", kind: .video, fileName: "12.mov", duration: Time(seconds: 4))
        project.media = [source, other]
        let bin = try project.addBin(name: "Day one")
        let nested = try project.addBin(name: "Interviews", in: bin)
        try project.moveToBin([source.id], nested)
        _ = try project.makeSubclip(of: source.id, name: "Opening line", in: bin)
        try project.setLabel(.blue, of: [source.id])
        try project.setNotes("Blue hour", of: source.id)
        let index = ProjectMediaIndex(project)
        for scope in [BinScope.everywhere, .inside(nil), .inside(bin), .under(bin)] {
            for term in ["", "take", "blue", "opening", "missing"] {
                var filter = MediaFilter()
                filter.scope = scope
                filter.text = term
                for sort in [MediaSort(), MediaSort(.duration, ascending: false), MediaSort(.label)] {
                    XCTAssertEqual(index.results(matching: filter, sortedBy: sort),
                                   project.panelItems(matching: filter, sortedBy: sort))
                }
            }
        }
        _ = try project.insert(media: source.id, inTrack: project.videoTracks[0].id, at: .zero)
        XCTAssertNotEqual(index.project, project)
        var used = MediaFilter()
        used.usage = .used
        used.includeSubclips = false
        XCTAssertTrue(index.results(matching: used, sortedBy: MediaSort()).isEmpty)
        let refreshed = ProjectMediaIndex(project).results(matching: used, sortedBy: MediaSort())
        XCTAssertEqual(refreshed.map(\.id), [source.id])
        XCTAssertEqual(refreshed.first?.usageCount, 1, "Linked video and audio count once.")
    }
}
