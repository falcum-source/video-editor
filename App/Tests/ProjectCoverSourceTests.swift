import EditorCore
import XCTest
@testable import Editor

final class ProjectCoverSourceTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var media: URL { root.appendingPathComponent("Media") }
    private var photo: URL { media.appendingPathComponent("still.png") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: photo)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func fixture(tracked: Bool = false) throws -> ProjectCoverSource {
        var edit = Project(name: "Cover")
        let item = MediaItem(name: "Photo", kind: tracked ? .video : .image, fileName: photo.lastPathComponent,
                             duration: Time(seconds: 3), width: 16, height: 16)
        edit.media = [item]
        let clip = try edit.insert(media: item.id, inTrack: edit.videoTracks[0].id, at: .zero)
        let mask = try edit.addMask(.ellipse, to: clip.id)
        try edit.updateMask(mask.id, in: clip.id) { $0.mode = .blur }
        if tracked {
            try edit.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: .zero, value: 0.1, easing: .hold)
        }
        try edit.nest(clipIDs: [clip.id])
        let file = root.appendingPathComponent("project.json")
        try ProjectFile.encode(edit).write(to: file)
        return ProjectCoverSource(project: edit, revision: try XCTUnwrap(MediaFileIdentity.readOnWorker(file)),
                                  file: file, jpeg: root.appendingPathComponent("thumbnail.jpg"),
                                  reviews: RecordingReviews(root: root.appendingPathComponent("Local"), project: edit.id))
    }

    func testReopeningAReplacementCannotApproveOldTracking() throws {
        let source = try fixture(tracked: true)
        let item = try XCTUnwrap(source.project.media.first { $0.kind == .video })
        let original = try XCTUnwrap(MediaFileIdentity.readOnWorker(photo))
        let reviewed = RecordingReviews.Source(item, .picture)
        XCTAssertNil(source.binding())
        try source.reviews.rememberNew([reviewed: original], in: media)
        let binding = try XCTUnwrap(source.binding(opened: PictureRevisions([:], videos: [item.id: original])))
        try Data([8, 9, 1]).write(to: photo, options: .atomic)
        let replacement = try XCTUnwrap(MediaFileIdentity.readOnWorker(photo))
        XCTAssertNil(source.binding(opened: PictureRevisions([:], videos: [item.id: replacement])))
        XCTAssertFalse(source.prepare(Data([1]), expected: binding))
    }

    func testMissingOldAndReplacedCoverBytesAreRejectedAcrossLaunches() throws {
        let source = try fixture()
        let bytes = Data([5, 6, 7])
        try bytes.write(to: source.jpeg)
        XCTAssertNil(source.verifiedJPEG())
        let binding = try XCTUnwrap(source.binding())
        XCTAssertFalse(binding.isEmpty)
        XCTAssertTrue(source.prepare(bytes, expected: binding))
        let cold = ProjectCoverSource(project: try ProjectFile.decode(Data(contentsOf: source.file)),
                                      revision: try XCTUnwrap(MediaFileIdentity.readOnWorker(source.file)),
                                      file: source.file, jpeg: source.jpeg, reviews: source.reviews)
        XCTAssertEqual(cold.verifiedJPEG(), bytes)
        try Data([9, 8, 7]).write(to: source.jpeg, options: .atomic)
        XCTAssertNil(cold.verifiedJPEG())
        try bytes.write(to: source.jpeg)
        try ProjectFile.encode(source.project).write(to: source.file, options: .atomic)
        XCTAssertNil(cold.verifiedJPEG())
        XCTAssertFalse(cold.prepare(bytes, expected: binding))
    }

    func testReplacementAtSameNameLengthAndDateInvalidatesOpenAndSavedCover() throws {
        let source = try fixture()
        let original = try XCTUnwrap(MediaFileIdentity.readOnWorker(photo))
        let loaded = PictureRevisions([photo.lastPathComponent: original])
        let binding = try XCTUnwrap(source.binding(opened: loaded))
        let bytes = Data([4, 9, 7])
        try bytes.write(to: source.jpeg)
        XCTAssertTrue(source.prepare(bytes, expected: binding))
        XCTAssertEqual(source.verifiedJPEG(), bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: photo.path)
        try Data([3, 2, 1]).write(to: photo, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(attributes[.modificationDate])],
                                              ofItemAtPath: photo.path)
        XCTAssertNil(source.binding(opened: loaded))
        XCTAssertNil(source.verifiedJPEG())
        XCTAssertFalse(source.prepare(bytes, expected: binding))
    }
}
