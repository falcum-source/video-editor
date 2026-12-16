import EditorCore
import XCTest
@testable import Editor

final class IsolatedSpeakerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID()
    private let route = [MediaAudioStream(index: 0, trackID: 1, channels: 1, name: "Host mic"),
                         MediaAudioStream(index: 2, trackID: 3, channels: 1)]
    private let mics = [0: 0, 1: 0, 2: 0, 3: 2, 4: 2, 5: 2]

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func file(_ assigned: Bool) -> Transcript {
        let words = (0..<6).map { index in
            TranscriptWord(text: "word", start: Time(seconds: 0.5 * Double(index)), duration: Time(seconds: 0.3))
        }
        var file = Transcript(mediaID: id, locale: "en", words: words)
        if assigned {
            file.speakers = ["Speaker 1", "Speaker 2"]
            for i in words.indices { file.words[i].speaker = i < 3 ? 0 : 1 }
        }
        return file
    }

    private func identity() throws -> MediaFileIdentity {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("recording")
        try Data([0]).write(to: url)
        return try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
    }

    func testRejectsMixedUnknownAndDuplicatedInputsAndDistinguishesStereoSides() {
        var altered = route
        altered[0].name = "Party mix"
        XCTAssertNil(IsolatedSpeaker.inputs(altered, split: false))
        altered = route
        altered[0].trackID = 0
        XCTAssertNil(IsolatedSpeaker.inputs(altered, split: false))
        altered[0].trackID = route[1].trackID
        XCTAssertNil(IsolatedSpeaker.inputs(altered, split: false))
        let stereo = [MediaAudioStream(index: 2, trackID: 5, channels: 2)]
        XCTAssertNil(IsolatedSpeaker.inputs(stereo, split: false))
        XCTAssertEqual(IsolatedSpeaker.inputs(stereo, split: true), [0: "Track 3 · Left", 1: "Track 3 · Right"])
    }

    func testNoOfferForPitchFallbackManualOrClearedWordsOrGroupOutsideMeasuredWords() throws {
        let identity = try identity()
        func offers(_ before: Transcript, _ after: Transcript, _ inputs: [Int: Int]) -> [Int: IsolatedSpeaker] {
            IsolatedSpeaker.offers(before: before, after: after, microphones: inputs, route: route,
                                   split: false, identity: identity)
        }
        let after = file(true)
        var short = mics
        short[5] = nil
        XCTAssertTrue(offers(file(false), after, short).isEmpty)
        var before = file(false)
        before.words[0].speaker = 0
        before.words[4].speakerCleared = true
        XCTAssertTrue(offers(before, after, mics).isEmpty)
        var mixed = after
        mixed.words[1].speaker = 1
        XCTAssertTrue(offers(file(false), mixed, mics).isEmpty)
        var overlap = after
        overlap.words[2].duration = Time(seconds: 1.25)
        XCTAssertTrue(offers(file(false), overlap, mics).isEmpty)
        var extra = after
        extra.words.append(TranscriptWord(text: "offscreen", start: Time(seconds: 4), duration: Time(seconds: 1)))
        extra.words[6].speaker = 0
        var earlier = file(false)
        earlier.words.append(extra.words[6])
        XCTAssertNil(offers(earlier, extra, mics)[0])
    }

    func testNameKeepsMembershipRouteAndOtherOfferUntilExplicitConfirmation() throws {
        let store = TranscriptStore(folder: root)
        let after = file(true)
        try store.saveDetected([id: after], streams: [id: [0, 2]], chosen: [id], inferred: true)
        let offers = IsolatedSpeaker.offers(before: file(false), after: after, microphones: mics,
                                              route: route, split: false, identity: try identity())
        store.isolatedSpeakers = [id: offers]
        let host = try XCTUnwrap(offers[0]), guest = try XCTUnwrap(offers[1])
        XCTAssertEqual(host.input, "Track 1 · Host mic")
        XCTAssertEqual(host.turns, 1)
        try store.nameIsolatedSpeaker(host, name: "  Riley  ")
        XCTAssertEqual(store.all[id]?.words, after.words)
        XCTAssertEqual(store.inferredSpeakerWords[id], Set(0..<6))
        XCTAssertEqual(store.isolatedSpeakers[id]?[1]?.id, guest.id)
        XCTAssertThrowsError(try store.nameIsolatedSpeaker(host, name: "Other"))
        XCTAssertNotNil(store.confirmSpeaker(1, in: id, words: [3]))
        XCTAssertThrowsError(try store.nameIsolatedSpeaker(guest, name: "Other"))
        let reopened = TranscriptStore(folder: root)
        XCTAssertEqual(reopened.all[id]?.speakers, ["Riley", "Speaker 2"])
        XCTAssertEqual(reopened.all[id]?.words, after.words)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [0, 2])
        XCTAssertTrue(reopened.isolatedSpeakers.isEmpty)
    }

    func testConfirmationRetiresOnlyItsMicAndUndoRestoresOnlyCurrentEvidence() throws {
        let store = TranscriptStore(folder: root)
        let after = file(true)
        try store.saveDetected([id: after], streams: [id: [0, 2]], chosen: [id], inferred: true)
        let offers = IsolatedSpeaker.offers(before: file(false), after: after, microphones: mics,
                                              route: route, split: false, identity: try identity())
        store.isolatedSpeakers = [id: offers]
        let host = try XCTUnwrap(offers[0]), guest = try XCTUnwrap(offers[1])
        let first = try XCTUnwrap(store.confirmSpeaker(0, in: id, words: [1]))
        XCTAssertNil(store.isolatedSpeakers[id]?[0])
        XCTAssertEqual(store.isolatedSpeakers[id]?[1]?.id, guest.id)
        XCTAssertTrue(store.undoConfirmation(first))
        XCTAssertEqual(store.isolatedSpeakers[id]?[0]?.id, host.id)
        XCTAssertEqual(store.isolatedSpeakers[id]?[1]?.id, guest.id)
        let second = try XCTUnwrap(store.confirmSpeaker(0, in: id, words: [2]))
        try store.nameIsolatedSpeaker(guest, name: "Guest")
        XCTAssertFalse(store.undoConfirmation(second))
        XCTAssertNil(store.isolatedSpeakers[id]?[0])
        XCTAssertEqual(store.all[id]?.speakers, ["Speaker 1", "Guest"])
        XCTAssertEqual(store.all[id]?.words, after.words)
        XCTAssertEqual(store.confirmedMicrophones[id], [0, 2])
    }

    func testRelinkCannotRestoreAnOfferForTheOldMicrophone() throws {
        let store = TranscriptStore(folder: root)
        let after = file(true)
        try store.saveDetected([id: after], streams: [id: [0, 2]], chosen: [id], inferred: true)
        let offers = IsolatedSpeaker.offers(before: file(false), after: after, microphones: mics,
                                            route: route, split: false, identity: try identity())
        store.isolatedSpeakers = [id: offers]
        let guest = try XCTUnwrap(offers[1])
        let confirmation = try XCTUnwrap(store.confirmSpeaker(0, in: id, words: [0]))
        try store.archiveForRelink(id, from: "original.mov", restoring: "next.mov")
        XCTAssertNil(store.isolatedSpeakers[id])
        XCTAssertFalse(store.undoConfirmation(confirmation))
        try store.saveDetected([id: after], streams: [id: [0, 2]], chosen: [id], inferred: true)
        XCTAssertThrowsError(try store.nameIsolatedSpeaker(guest, name: "Wrong guest"))
        XCTAssertEqual(store.all[id], after)
    }

    func testAnotherWindowChangingTheSameIDWins() throws {
        let store = TranscriptStore(folder: root)
        let after = file(true)
        try store.saveDetected([id: after], streams: [id: [0, 2]], inferred: true)
        let offers = IsolatedSpeaker.offers(before: file(false), after: after, microphones: mics,
                                              route: route, split: false, identity: try identity())
        store.isolatedSpeakers = [id: offers]
        let other = TranscriptStore(folder: root)
        var edited = after
        edited.speakers[0] = "Jamie"
        try other.save(edited)
        let host = try XCTUnwrap(offers[0])
        XCTAssertThrowsError(try store.nameIsolatedSpeaker(host, name: "Sam"))
        XCTAssertEqual(TranscriptStore(folder: root).all[id], edited)
    }
}
