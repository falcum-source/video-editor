import EditorCore
import XCTest
@testable import Editor

final class ArchiveInboxTests: XCTestCase {
    @MainActor
    func testCancellingFirstImportStillOpensTheNextArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let inbox = ArchiveInbox()
        let source = root.appendingPathComponent("Source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Second.destinova")
        let made = try await ProjectArchiver.export(Project(name: "Second"), from: source, to: url,
                                                    options: ArchiveOptions(media: .none))
        inbox.connect(AppSession(store: store))
        // Do this in one turn on the main actor. The first job must stop before
        // it tries to open a missing file, and must never cancel the next job.
        inbox.receive(root.appendingPathComponent("First.destinova"))
        inbox.receive(made.url)
        inbox.cancelCurrent()
        XCTAssertTrue(inbox.cancelling)
        let deadline = Date().addingTimeInterval(10)
        while inbox.percent != nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(inbox.percent)
        XCTAssertFalse(inbox.cancelling)
        XCTAssertEqual(store.summaries.map(\.name), ["Second"])
        XCTAssertEqual(inbox.notices.count, 1)
        XCTAssertTrue(inbox.notices.first?.contains("Second") == true)
    }
}
