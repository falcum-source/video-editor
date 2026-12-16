import EditorCore
import XCTest
@testable import Editor

final class CaptionDraftTests: XCTestCase {
    private func fixture(_ seed: Project = Project(name: "Drafts")) throws -> (Project, [CaptionDraft]) {
        var project = seed
        let first = TimeRange(start: .zero, duration: Time(seconds: 2))
        let middle = TimeRange(start: first.end, duration: Time(seconds: 2))
        let last = TimeRange(start: middle.end, duration: Time(seconds: 1))
        let text = "Hello **** now."
        var parts = Project.wordsByLength(text, over: first, speaker: 1)
        parts[1].speaker = 3
        let track = try project.addCaptions(timed: [
            TimedCaption(text: text, range: first, words: parts),
            TimedCaption(text: "Confirmed", range: middle),
            TimedCaption(text: "We leave.", range: last, words: Project.wordsByLength("We leave.", over: last, speaker: 3))
        ])
        let saved = try XCTUnwrap(project.tracks.first { $0.id == track })
        let windows = [first, TimeRange(start: Time(seconds: 4.1), duration: Time(seconds: 0.1)),
                       TimeRange(start: Time(seconds: 4.6), duration: Time(seconds: 0.2))]
        return (project, CaptionDraft.lines(in: saved, windows: windows))
    }

    func testReviewShowsOnlyAffectedCleanedLinesAndPreservesStarsAndSpeakers() throws {
        let (project, rows) = try fixture()
        XCTAssertEqual(rows.map(\.text), ["Hello **** now.", "We leave."])
        let row = try XCTUnwrap(rows.first)
        let clip = try XCTUnwrap(project.clip(row.id))
        let was = try XCTUnwrap(clip.title)
        let changed = try row.corrected("مرحبا **** now.", in: clip)
        XCTAssertEqual(changed.words.map(\.text), ["مرحبا", "****", "now."])
        XCTAssertEqual(changed.words.map(\.speaker), [1, 3, 1])
        XCTAssertEqual(changed.words.map(\.start), was.words.map(\.start))
        XCTAssertEqual(changed.words.map(\.duration), was.words.map(\.duration))
        for unsafe in ["Hello secret now.", "Hello now.", "Hello now ****", "  "] {
            XCTAssertThrowsError(try row.corrected(unsafe, in: clip))
        }
        var twoVoices = clip
        twoVoices.title?.text = "Hello everyone now."
        let mixed = CaptionDraft(id: row.id, start: row.start, text: "Hello everyone now.")
        XCTAssertThrowsError(try mixed.corrected("Hi team", in: twoVoices))
        XCTAssertThrowsError(try row.corrected("New", in: twoVoices))
        let single = try XCTUnwrap(rows.last)
        let last = try XCTUnwrap(project.clip(single.id))
        let longer = try single.corrected("We leave today.", in: last)
        XCTAssertEqual(longer.words.map(\.speaker), [3, 3, 3])
        XCTAssertEqual(longer.words.map(\.text), ["We", "leave", "today."])
        XCTAssertEqual(longer.words.reduce(Time.zero) { $0 + $1.duration }, last.duration)
    }

    @MainActor
    func testOneEditKeepsOtherDraftsAndGapsUntilUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let (project, rows) = try fixture(store.create(name: "Review"))
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(project.id)
        }
        let progress = model.captionProgress
        let gaps = [TimeRange(start: Time(seconds: 3), duration: Time(seconds: 0.5))]
        let ledger = store.captionDrafts(project.id)
        try ledger.record(rows, in: project)
        await model.restoreCaptionDrafts()
        XCTAssertEqual(progress.reviewDrafts, rows)
        progress.rememberGaps(gaps, drafts: rows, in: model)
        XCTAssertEqual(progress.reviewCount, 3)
        let first = try XCTUnwrap(rows.first)
        let last = try XCTUnwrap(rows.last)
        do { try await model.reviewCaption(first, text: "Reveal it now"); XCTFail("Invalid review was accepted") }
        catch is CaptionDraft.Issue {}
        XCTAssertFalse(model.canUndo)
        XCTAssertEqual(progress.reviewDrafts, rows)
        try await model.reviewCaption(first, text: "Bonjour **** now.")
        XCTAssertEqual(model.project.clip(first.id)?.title?.words.first?.text, "Bonjour")
        XCTAssertEqual(progress.reviewDrafts, [last])
        do { try await model.reviewCaption(first, text: first.text); XCTFail("Invalid review was accepted") }
        catch is CaptionDraft.Issue {}
        try await model.reviewCaption(last, text: last.text)
        XCTAssertTrue(progress.reviewDrafts.isEmpty)
        XCTAssertEqual(progress.reviewGaps, gaps)
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertEqual(progress.reviewCount, 0)
        await model.restoreCaptionDrafts()
        XCTAssertEqual(progress.reviewDrafts, [first])
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        model.redo()
        await model.restoreCaptionDrafts()
        XCTAssertTrue(progress.reviewDrafts.isEmpty)
        do { try await model.reviewCaption(last, text: "Stale."); XCTFail("Invalid review was accepted") }
        catch is CaptionDraft.Issue {}
    }
}
