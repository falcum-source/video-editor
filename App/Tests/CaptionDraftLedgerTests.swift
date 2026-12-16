import EditorCore
import XCTest
@testable import Editor

final class CaptionDraftLedgerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func fixture() throws -> (Project, Int, [CaptionDraft], CaptionDraftLedger) {
        var project = Project(name: "Drafts")
        let range = TimeRange(start: .zero, duration: Time(seconds: 2))
        let text = "Private phrase ****"
        let id = try project.addCaptions(timed: [
            TimedCaption(text: text, range: range, words: Project.wordsByLength(text, over: range, speaker: 1)),
            TimedCaption(text: "éclair", range: TimeRange(start: range.end, duration: range.duration))
        ])
        let i = try XCTUnwrap(project.tracks.firstIndex { $0.id == id })
        let rows = CaptionDraft.lines(in: project.tracks[i], windows: [.init(start: .zero, duration: project.duration)])
        let ledger = CaptionDraftLedger(projectID: project.id, file: root.appendingPathComponent("review"))
        try ledger.record(rows, in: project)
        return (project, i, rows, ledger)
    }

    func testRestoreMatchesOnlyOriginalClipTextAndTiming() throws {
        let (original, index, rows, ledger) = try fixture()
        XCTAssertEqual(rows.count, 2)
        let data = try Data(contentsOf: ledger.file)
        XCTAssertNil(data.range(of: Data("Private".utf8)))
        XCTAssertNil(data.range(of: Data("éclair".utf8)))
        var reopened = try ProjectFile.decode(ProjectFile.encode(original))
        reopened.name = "Renamed"
        reopened.tracks[index].name = "Other name"
        XCTAssertEqual(try ledger.pending(in: reopened), rows)
        let changes: [(inout Clip) -> Void] = [
            { $0.id = UUID() }, { $0.mediaID = UUID() },
            { $0.start = Time(flicks: 1) }, { $0.sourceStart = Time(flicks: 1) },
            { $0.duration = Time(seconds: 1) }, { $0.reversed = true },
            { $0.title?.text = "Manual" }, { $0.title?.words[0].text = "Manual" },
            { $0.title?.words[0].duration = Time(flicks: 1) }
        ]
        for change in changes {
            var copy = reopened
            change(&copy.tracks[index].clips[0])
            XCTAssertEqual(try ledger.pending(in: copy), [rows[1]])
            XCTAssertThrowsError(try ledger.keep(rows[0], in: copy))
        }
        try ledger.keep(rows[1], in: reopened)
        XCTAssertEqual(try ledger.pending(in: original), [rows[0]])
    }

    func testRejectWrongProjectDuplicateClipAndCorruptedLedger() throws {
        let (original, index, rows, ledger) = try fixture()
        var copy = original
        copy.id = UUID()
        XCTAssertThrowsError(try ledger.pending(in: copy))
        XCTAssertThrowsError(try CaptionDraftLedger(projectID: copy.id, file: ledger.file).pending(in: copy))
        copy = original
        copy.tracks[index].clips.append(original.tracks[index].clips[0])
        XCTAssertThrowsError(try ledger.pending(in: copy))
        copy = original
        copy.tracks[index].id = UUID()
        XCTAssertTrue(try ledger.pending(in: copy).isEmpty)
        copy.tracks[index].id = original.tracks[index].id
        copy.tracks[index].locked = true
        XCTAssertTrue(try ledger.pending(in: copy).isEmpty)
        copy.tracks[index].locked = false
        copy.tracks[index].hidden = true
        XCTAssertTrue(try ledger.pending(in: copy).isEmpty)
        var data = try Data(contentsOf: ledger.file)
        data[0] ^= 1
        try data.write(to: ledger.file)
        XCTAssertThrowsError(try ledger.pending(in: original))
        XCTAssertThrowsError(try ledger.record(rows, in: original))
        XCTAssertThrowsError(try ledger.keep(rows[0], in: original))
        XCTAssertEqual(try Data(contentsOf: ledger.file), data)
    }

    func testSequenceSwitchRestoresOnlyFocusedSequence() throws {
        var (project, _, rows, ledger) = try fixture()
        let id = try project.newSequence(name: "Nested")
        var nested = try XCTUnwrap(project.focused(on: id))
        nested.tracks = project.tracks
        XCTAssertTrue(try ledger.pending(in: nested).isEmpty)
        nested.tracks = []
        let track = try nested.addCaptions(timed: [
            TimedCaption(text: "Nested", range: TimeRange(start: .zero, duration: Time(seconds: 2)))
        ])
        let added = try XCTUnwrap(nested.tracks.first { $0.id == track })
        let subrows = CaptionDraft.lines(in: added, windows: [.init(start: .zero, duration: nested.duration)])
        XCTAssertEqual(subrows.count, 1)
        try ledger.record(subrows, in: nested)
        project.absorb(nested)
        XCTAssertEqual(try ledger.pending(in: project), rows)
        XCTAssertEqual(try ledger.pending(in: XCTUnwrap(project.focused(on: id))), subrows)
    }
}
