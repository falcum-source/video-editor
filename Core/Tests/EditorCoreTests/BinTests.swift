import XCTest
@testable import EditorCore

/// Random Project panel edits for the random-edit test (EditTests.swift, cases 68–71).
enum BinEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, clip: Clip?, time: Time, media: [UUID],
                                                 dice: inout R) throws {
        let bins = p.panel.bins.map(\.id)
        let items = p.media.map(\.id) + p.panel.subclips.map(\.id)
        func someBin() -> UUID? { Int.random(in: 0..<4, using: &dice) == 0 ? nil : bins.randomElement(using: &dice) }
        switch Int.random(in: 0..<9, using: &dice) {
        case 0: try p.addBin(name: ["", "Shots", "B-roll"].randomElement(using: &dice)!, in: someBin())
        case 1:
            if let b = bins.randomElement(using: &dice) { try p.moveBin(b, into: someBin()) }
        case 2:
            if let b = bins.randomElement(using: &dice) { try p.removeBin(b) }
        case 3:
            let picked = (0..<Int.random(in: 1...3, using: &dice)).compactMap { _ in (items + bins).randomElement(using: &dice) }
            try p.moveToBin(picked, someBin())
        case 4:
            if let id = items.randomElement(using: &dice) {
                switch Int.random(in: 0..<4, using: &dice) {
                case 0: try p.setLabel(Bool.random(using: &dice) ? MediaLabel.allCases.randomElement(using: &dice) : nil, of: [id])
                case 1: try p.setRating(Int.random(in: -2...7, using: &dice), of: [id])
                case 2: try p.setFlag(MediaFlag.allCases.randomElement(using: &dice)!, of: [id])
                default: try p.setNotes(Bool.random(using: &dice) ? "" : "note", of: id)
                }
            }
        case 5:
            // A subclip of a file or of another subclip, sometimes outside the media (refused).
            if let id = (media + p.panel.subclips.map(\.id)).randomElement(using: &dice) {
                let a = Time(seconds: Double.random(in: -2...70, using: &dice))
                let b = a + Time(seconds: Double.random(in: -1...20, using: &dice))
                try p.makeSubclip(of: id, range: TimeRange(start: a, end: b), in: someBin())
            }
        case 6:
            if let sub = p.panel.subclips.randomElement(using: &dice) {
                let track = p.tracks.randomElement(using: &dice)!
                let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
                try p.insert(item: sub.id, inTrack: track.id, at: time, mode: mode, linkSound: Bool.random(using: &dice))
            }
        case 7:
            if let id = (items + bins).randomElement(using: &dice) { try p.removePanelItems([id]) }
        default:
            if let sub = p.panel.subclips.randomElement(using: &dice) {
                let a = Time(seconds: Double.random(in: -1...30, using: &dice))
                try p.setSubclipRange(sub.id, TimeRange(start: a, duration: Time(seconds: Double.random(in: -1...10, using: &dice))))
            }
        }
    }
}

final class BinTests: XCTestCase {
    // MARK: Saving

    func testOldProjectsOpenWithEverythingAtTheTopAndSaveNoPanel() throws {
        let (p, video, _, _, _, _) = makeProject()
        let data = try ProjectFile.encode(p)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"panel\""))
        let back = try ProjectFile.decode(data)
        XCTAssertEqual(back, p)
        XCTAssertTrue(back.panel.isEmpty)
        XCTAssertEqual(back.binContents(nil).items.map(\.id).first, video)
        XCTAssertEqual(back.binContents(nil).items.count, 3)
    }

    func testPanelSavesAndComesBack() throws {
        var (p, video, audio, _, _, _) = makeProject()
        let bin = try p.addBin(name: "Shots")
        let inner = try p.addBin(name: "Day 1", in: bin)
        try p.moveToBin([video], inner)
        try p.setLabel(.mango, of: [video, bin])
        try p.setRating(4, of: [audio])
        try p.setFlag(.favorite, of: [audio])
        try p.setNotes("the good take", of: video)
        let sub = try p.makeSubclip(of: video, range: TimeRange(start: s(1), end: s(3)), name: "Jump")
        try p.addSmartBin(name: "Four stars", filter: { var f = MediaFilter(); f.minRating = 4; return f }())
        p.setDetails(MediaDetails(added: Date(timeIntervalSince1970: 1000), created: Date(timeIntervalSince1970: 10),
                                  videoCodec: "HEVC", audioCodec: "AAC"), of: video)
        let back = try ProjectFile.decode(try ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.binOf(sub), inner)
        XCTAssertEqual(back.problems(), [])
    }

    func testOlderPanelEntriesDecodeWithDefaults() throws {
        let id = UUID()
        let json = "{\"entries\":[{\"id\":\"\(id.uuidString)\"}],\"bins\":[]}"
        let panel = try JSONDecoder().decode(ProjectPanel.self, from: Data(json.utf8))
        XCTAssertEqual(panel.entries.first?.rating, 0)
        XCTAssertEqual(panel.entries.first?.flag, MediaFlag.none)
        XCTAssertEqual(panel.subclips, [])
        let filter = try JSONDecoder().decode(MediaFilter.self, from: Data("{\"text\":\"a\"}".utf8))
        XCTAssertEqual(filter.scope, .everywhere)
        XCTAssertTrue(filter.includeSubclips)
    }

    // MARK: Bins

    func testBinsNestMoveAndRemoveIntoTheirParent() throws {
        var (p, video, audio, image, _, _) = makeProject()
        let a = try p.addBin(name: "A")
        let b = try p.addBin(name: "B", in: a)
        let c = try p.addBin(name: "C", in: b)
        let smart = try p.addSmartBin(name: "Videos", filter: MediaFilter(categories: [.video], scope: .under(b)), in: b)
        try p.moveToBin([video, audio], b)
        try p.moveToBin([image], c)
        XCTAssertEqual(p.binPath(c).map(\.name), ["A", "B", "C"])
        XCTAssertThrowsError(try p.moveBin(a, into: c)) { XCTAssertEqual($0 as? BinError, .wouldContainItself) }
        XCTAssertThrowsError(try p.moveBin(a, into: a)) { XCTAssertEqual($0 as? BinError, .wouldContainItself) }
        XCTAssertThrowsError(try p.moveToBin([a], c)) { XCTAssertEqual($0 as? BinError, .wouldContainItself) }
        XCTAssertThrowsError(try p.moveToBin([video], UUID())) { XCTAssertEqual($0 as? BinError, .noSuchBin) }
        XCTAssertThrowsError(try p.moveToBin([UUID()], a)) { XCTAssertEqual($0 as? BinError, .noSuchItem) }

        try p.removeBin(b)
        XCTAssertEqual(p.binOf(video), a)
        XCTAssertEqual(p.binOf(audio), a)
        XCTAssertEqual(p.panel.bin(c)?.parent, a)
        XCTAssertEqual(p.panel.smartBin(smart)?.parent, a)
        // The smart bin that looked under B looks under A now.
        XCTAssertEqual(p.panel.smartBin(smart)?.filter.scope, .under(a))
        XCTAssertEqual(p.binContents(a).bins.map(\.name), ["C"])
        XCTAssertEqual(Set(p.binContents(a).items.map(\.id)), [video, audio])

        try p.removeBin(a)
        XCTAssertEqual(p.binOf(video), nil)
        XCTAssertEqual(p.panel.bin(c)?.parent, nil)
        try p.moveToBin([video, audio], nil)
        try p.removeBin(c)
        try p.removePanelItems([smart])
        // Back at the top with nothing kept: no panel in the file.
        XCTAssertNil(p.panelStore)
        XCTAssertEqual(p.problems(), [])
    }

    func testBinNamesAndRenaming() throws {
        var (p, video, _, _, _, _) = makeProject()
        let one = try p.addBin()
        let two = try p.addBin(name: "  ")
        XCTAssertEqual(p.panel.bin(one)?.name, "Bin")
        XCTAssertEqual(p.panel.bin(two)?.name, "Bin 2")
        try p.renamePanelItem(one, to: "Interviews")
        try p.renamePanelItem(two, to: "")
        XCTAssertEqual(p.panel.bin(two)?.name, "Bin 2")
        try p.renamePanelItem(video, to: "Opening shot")
        XCTAssertEqual(p.mediaItem(video)?.name, "Opening shot")
        XCTAssertThrowsError(try p.renamePanelItem(UUID(), to: "x"))
    }

    func testRenamingASequenceRenamesItsNestedSequence() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.nest(clipIDs: [clip.id])
        let seq = p.nested[0].id
        try p.renamePanelItem(seq, to: "Intro")
        XCTAssertEqual(p.nestedSequence(seq)?.name, "Intro")
        XCTAssertEqual(p.mediaItem(seq)?.name, "Intro")
    }

    // MARK: Labels, ratings, notes

    func testLabelsRatingsFlagsAndNotes() throws {
        var (p, video, audio, _, _, _) = makeProject()
        let bin = try p.addBin(name: "Music")
        try p.setLabel(.forest, of: [audio, bin])
        XCTAssertEqual(p.panel.entry(audio)?.label, .forest)
        XCTAssertEqual(p.panel.bin(bin)?.label, .forest)
        try p.setRating(9, of: [video])
        XCTAssertEqual(p.panel.entry(video)?.rating, 5)
        try p.setRating(-1, of: [video])
        XCTAssertNil(p.panel.entry(video))
        // One unknown id: nothing changes.
        let before = p
        XCTAssertThrowsError(try p.setLabel(.rose, of: [bin, UUID()]))
        XCTAssertEqual(p, before)
        try p.setFlag(.reject, of: [video])
        try p.setNotes("too dark", of: video)
        XCTAssertEqual(p.panelItem(video)?.flag, .reject)
        XCTAssertEqual(p.panelItem(video)?.notes, "too dark")
        XCTAssertEqual(MediaLabel.mango.rgb.red, Double(0xF7) / 255, accuracy: 1e-9)
    }

    // MARK: Subclips

    func testSubclipIsOnFramesInsideItsMediaAndInTheMediasBin() throws {
        var (p, video, _, image, _, _) = makeProject()
        p.settings.frameRate = .ntsc30
        let bin = try p.addBin(name: "Shots")
        try p.moveToBin([video], bin)
        let sub = try p.makeSubclip(of: video, range: TimeRange(start: s(1.01), end: s(99)))
        let r = try XCTUnwrap(p.panel.subclip(sub)?.range)
        XCTAssertEqual(r.start, FrameRate.ntsc30.snap(s(1.01)))
        XCTAssertEqual(r.end, s(10))
        XCTAssertEqual(p.binOf(sub), bin)
        XCTAssertEqual(p.panel.subclip(sub)?.name, "clip subclip")
        let second = try p.makeSubclip(of: video)
        XCTAssertEqual(p.panel.subclip(second)?.name, "clip subclip 2")
        XCTAssertEqual(p.panel.subclip(second)?.range, TimeRange(start: .zero, duration: s(10)))
        XCTAssertThrowsError(try p.makeSubclip(of: image)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.makeSubclip(of: video, range: TimeRange(start: s(12), end: s(14)))) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        XCTAssertThrowsError(try p.makeSubclip(of: video, range: TimeRange(start: s(2), duration: Time(flicks: 10))))
        // A subclip of a subclip stays inside it.
        let inner = try p.makeSubclip(of: sub, range: TimeRange(start: .zero, end: s(5)), name: "Inner")
        XCTAssertEqual(p.panel.subclip(inner)?.range.start, r.start)
        XCTAssertEqual(p.panel.subclip(inner)?.mediaID, video)
        // The source marks are the default range.
        try p.setSourceIn(video, s(2))
        try p.setSourceOut(video, s(4))
        let marked = try p.makeSubclip(of: video)
        XCTAssertEqual(p.panel.subclip(marked)?.range, TimeRange(start: FrameRate.ntsc30.snap(s(2)), end: FrameRate.ntsc30.snap(s(4))))
        XCTAssertEqual(p.problems(), [])
    }

    func testPlacingASubclipUsesItsRangeAndLinksItsSound() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        let sub = try p.makeSubclip(of: video, range: TimeRange(start: s(2), end: s(5)))
        let clip = try p.insert(item: sub, inTrack: v1, at: s(1))
        XCTAssertEqual(clip.sourceStart, s(2))
        XCTAssertEqual(clip.duration, s(3))
        let sound = try XCTUnwrap(p.linkedSound(of: clip))
        XCTAssertEqual(sound.sourceStart, s(2))
        XCTAssertEqual(sound.duration, s(3))
        XCTAssertEqual(p.track(a1)?.clips.count, 1)
        // The media item kept its own length.
        XCTAssertEqual(p.mediaItem(video)?.duration, s(10))
        // Changing or removing the subclip leaves the clip alone.
        try p.setSubclipRange(sub, TimeRange(start: s(6), end: s(8)))
        XCTAssertEqual(p.clip(clip.id)?.sourceStart, s(2))
        try p.removePanelItems([sub])
        XCTAssertEqual(p.clip(clip.id)?.sourceStart, s(2))
        XCTAssertEqual(p.problems(), [])
        // A media item through the same call.
        let whole = try p.insert(item: video, inTrack: v1, at: s(20))
        XCTAssertEqual(whole.duration, s(10))
        XCTAssertThrowsError(try p.insert(item: UUID(), inTrack: v1, at: .zero))
    }

    func testRipplingInASubclipPushesByItsLength() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let later = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        let sub = try p.makeSubclip(of: video, range: TimeRange(start: s(1), end: s(2)))
        _ = try p.insert(item: sub, inTrack: v1, at: .zero, mode: .ripple, linkSound: false)
        XCTAssertEqual(p.clip(later.id)?.start, s(1))
        XCTAssertEqual(p.problems(), [])
    }

    func testThreePointEditOfASubclipKeepsTheMediasMarks() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.setSourceIn(video, s(7))
        let sub = try p.makeSubclip(of: video, range: TimeRange(start: s(1), end: s(4)))
        let placed = try p.sourceEdit(item: sub, marks: TimeRange(start: s(2), end: s(9)), mode: .overwrite,
                                      at: s(3), videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(placed.count, 2)
        XCTAssertEqual(placed[0].sourceStart, s(2))
        XCTAssertEqual(placed[0].duration, s(2))
        XCTAssertEqual(placed[0].start, s(3))
        XCTAssertEqual(p.sourceMarks(of: video)?.inPoint, s(7))
        XCTAssertNil(p.sourceMarks(of: video)?.outPoint)
        XCTAssertThrowsError(try p.sourceEdit(item: sub, marks: TimeRange(start: s(5), end: s(6)), mode: .insert,
                                              at: .zero, videoTrack: v1, audioTrack: nil))
    }

    func testExplicitRangeOverridesButPreservesSourceMarks() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.setSourceIn(video, s(7))
        let placed = try p.sourceEdit(item: video, marks: TimeRange(start: s(1), end: s(4)), mode: .insert,
                                      at: .zero, videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(placed.count, 2)
        for clip in placed {
            XCTAssertEqual(clip.sourceStart, s(1))
            XCTAssertEqual(clip.duration, s(3))
        }
        XCTAssertEqual(p.sourceMarks(of: video)?.inPoint, s(7))
        XCTAssertNil(p.sourceMarks(of: video)?.outPoint)
        XCTAssertEqual(p.problems(), [])
    }

    func testManySubclipsInANewBin() throws {
        var (p, video, _, _, _, _) = makeProject()
        let outer = try p.addBin(name: "Footage")
        try p.moveToBin([video], outer)
        let made = try p.makeSubclips(of: video, ranges: [TimeRange(start: .zero, end: s(2)),
                                                          TimeRange(start: s(2), end: s(2)),   // empty: skipped
                                                          TimeRange(start: s(2), end: s(6))],
                                      names: ["Wide"], inNewBin: "Scenes", addedAt: Date(timeIntervalSince1970: 5))
        let bin = try XCTUnwrap(made.bin)
        XCTAssertEqual(p.panel.bin(bin)?.parent, outer)
        XCTAssertEqual(made.subclips.map { p.panel.subclip($0)!.name }, ["Wide", "clip shot 3"])
        XCTAssertEqual(Set(p.binContents(bin).items.map(\.id)), Set(made.subclips))
        XCTAssertEqual(p.panelItem(made.subclips[0])?.details?.added, Date(timeIntervalSince1970: 5))
        XCTAssertThrowsError(try p.makeSubclips(of: UUID(), ranges: []))
    }

    // MARK: Removing

    func testRemovingItemsOnlyTakesUnusedMediaAndItsSubclips() throws {
        var (p, video, audio, image, v1, _) = makeProject()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        let sub = try p.makeSubclip(of: audio, range: TimeRange(start: .zero, end: s(1)))
        try p.setRating(3, of: [sub, audio])
        let before = p
        XCTAssertThrowsError(try p.removePanelItems([audio, video])) { XCTAssertEqual($0 as? BinError, .inUse) }
        XCTAssertEqual(p, before)
        let gone = try p.removePanelItems([audio, image])
        XCTAssertEqual(gone.map(\.id), [audio, image])
        XCTAssertNil(p.panel.subclip(sub))
        XCTAssertNil(p.panelStore)
        XCTAssertEqual(p.problems(), [])
    }

    func testRemoveUnusedMediaTakesSubclipsAndUnusedSequencesAlong() throws {
        var (p, video, audio, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let compound = try p.nest(clipIDs: [clip.id])
        let seq = try XCTUnwrap(p.clip(compound)?.mediaID)
        _ = try p.unnest(compound)
        // The sequence is now unused; the video is used on the main timeline again.
        let sub = try p.makeSubclip(of: audio)
        try p.setFlag(.favorite, of: [audio, video])
        let removed = p.removeUnusedMedia()
        XCTAssertTrue(removed.map(\.id).contains(seq))
        XCTAssertNil(p.nestedSequence(seq))
        XCTAssertNil(p.panel.subclip(sub))
        XCTAssertNil(p.panel.entry(audio))
        XCTAssertEqual(p.panel.entry(video)?.flag, .favorite)
        XCTAssertEqual(p.problems(), [])
    }

    func testUnusedMediaCountsNestedSequences() throws {
        var (p, video, audio, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.nest(clipIDs: [clip.id])
        XCTAssertFalse(p.unusedMedia.map(\.id).contains(video))
        XCTAssertTrue(p.unusedMedia.map(\.id).contains(audio))
        let seq = p.nested[0].id
        // Inside the sequence the main timeline isn't there: the open sequence itself never counts as unused.
        let view = try XCTUnwrap(p.focused(on: seq))
        XCTAssertFalse(view.unusedMedia.map(\.id).contains(seq))
    }

    // MARK: Usage

    func testWhereUsedCoversEveryTimelineAndLinkGroupsCountOnce() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let first = try p.insert(media: video, inTrack: v1, at: .zero)
        let second = try p.insert(media: video, inTrack: v1, at: s(20))
        _ = try p.insert(media: audio, inTrack: a1, at: s(40))
        XCTAssertEqual(p.usageCount(video), 2)
        XCTAssertEqual(p.whereUsed(video).count, 4)   // two pictures and their sounds
        try p.nest(clipIDs: [second.id])
        let seq = p.nested[0].id
        let uses = p.whereUsed(video)
        XCTAssertEqual(Set(uses.map(\.sequenceID)), [nil, seq])
        XCTAssertEqual(p.usageCount(video), 2)
        XCTAssertEqual(p.usageCount(seq), 1)
        XCTAssertEqual(p.panelItem(audio)?.usageCount, 1)
        XCTAssertEqual(uses.first { $0.clipID == first.id }?.range, first.range)
        XCTAssertEqual(p.whereUsed(UUID()), [])
    }

    func testSubclipUsageIsItsMediasClipsInItsRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let early = try p.makeSubclip(of: video, range: TimeRange(start: .zero, end: s(2)))
        let late = try p.makeSubclip(of: video, range: TimeRange(start: s(8), end: s(10)))
        _ = try p.insert(item: early, inTrack: v1, at: .zero, linkSound: false)
        XCTAssertEqual(p.usageCount(early), 1)
        XCTAssertEqual(p.usageCount(late), 0)
        let filter = MediaFilter(usage: .unused)
        XCTAssertTrue(p.panelItems(matching: filter).map(\.id).contains(late))
        XCTAssertFalse(p.panelItems(matching: filter).map(\.id).contains(early))
    }

    // MARK: Search and sort

    private func searchProject() throws -> (Project, ids: [String: UUID]) {
        var p = Project(name: "Search")
        let a = MediaItem(name: "Beach wide", kind: .video, fileName: "a.mov", duration: s(30), width: 3840, height: 2160,
                          frameRate: .fps60, hasAudio: true)
        let b = MediaItem(name: "beach close", kind: .video, fileName: "b.mov", duration: s(5), width: 1080, height: 1920,
                          frameRate: .ntsc30, hasAudio: true)
        let c = MediaItem(name: "Song", kind: .audio, fileName: "c.m4a", duration: s(120), hasAudio: true)
        var gif = MediaItem(name: "Party", kind: .image, fileName: "d.gif", duration: .zero, width: 400, height: 400)
        gif.animation = StillAnimation(frameDurations: [s(0.1), s(0.1)])
        let photo = MediaItem(name: "Café", kind: .image, fileName: "e.heic", duration: .zero, width: 4032, height: 3024)
        let title = MediaItem(name: "Title", kind: .title, fileName: "", duration: .zero)
        p.media = [a, b, c, gif, photo, title]
        return (p, ["a": a.id, "b": b.id, "c": c.id, "gif": gif.id, "photo": photo.id, "title": title.id])
    }

    func testFilterByTextKindSizeRateAndLength() throws {
        var (p, ids) = try searchProject()
        try p.setNotes("sunset light", of: ids["b"]!)
        func names(_ f: MediaFilter) -> [String] { p.panelItems(matching: f).map(\.name) }
        XCTAssertEqual(names(MediaFilter(text: "BEACH")), ["beach close", "Beach wide"])
        XCTAssertEqual(names(MediaFilter(text: "beach sunset")), ["beach close"])
        XCTAssertEqual(names(MediaFilter(text: "cafe")), ["Café"])
        XCTAssertEqual(names(MediaFilter(categories: [.gif, .graphic])), ["Party", "Title"])
        XCTAssertEqual(names(MediaFilter(categories: [.picture])), ["Café"])
        var f = MediaFilter()
        f.minShortSide = 2160
        XCTAssertEqual(names(f), ["Beach wide", "Café"])
        f.categories = [.video]
        XCTAssertEqual(names(f), ["Beach wide"])
        f = MediaFilter(); f.shape = .portrait
        XCTAssertEqual(names(f), ["beach close"])
        f = MediaFilter(); f.minFrameRate = 29.97; f.maxFrameRate = 30
        XCTAssertEqual(names(f), ["beach close"])
        f = MediaFilter(); f.minDuration = s(10)
        XCTAssertEqual(names(f), ["Beach wide", "Song"])
        f = MediaFilter(); f.maxDuration = s(10); f.categories = [.video, .audio]
        XCTAssertEqual(names(f), ["beach close"])
    }

    func testFilterByLabelRatingFlagUsageAndBin() throws {
        var (p, ids) = try searchProject()
        let bin = try p.addBin(name: "Beach")
        let inner = try p.addBin(name: "Close", in: bin)
        try p.moveToBin([ids["a"]!], bin)
        try p.moveToBin([ids["b"]!], inner)
        try p.setLabel(.cerulean, of: [ids["a"]!, ids["c"]!])
        try p.setRating(5, of: [ids["c"]!])
        try p.setRating(3, of: [ids["a"]!])
        try p.setFlag(.reject, of: [ids["photo"]!])
        _ = try p.insert(media: ids["c"]!, inTrack: p.audioTracks[0].id, at: .zero)
        func names(_ f: MediaFilter) -> [String] { p.panelItems(matching: f).map(\.name) }
        var f = MediaFilter(); f.labels = [.cerulean]
        XCTAssertEqual(names(f), ["Beach wide", "Song"])
        f = MediaFilter(); f.minRating = 4
        XCTAssertEqual(names(f), ["Song"])
        f = MediaFilter(); f.flags = [.none, .favorite]
        XCTAssertFalse(names(f).contains("Café"))
        XCTAssertEqual(names(MediaFilter(usage: .used)), ["Song"])
        XCTAssertEqual(names(MediaFilter(scope: .inside(bin))), ["Beach wide"])
        XCTAssertEqual(names(MediaFilter(scope: .under(bin))), ["beach close", "Beach wide"])
        XCTAssertEqual(names(MediaFilter(scope: .inside(nil))).count, 4)

        // A smart bin follows the project as it changes.
        f = MediaFilter(); f.minRating = 3
        let smart = try p.addSmartBin(name: "Good", filter: f, sort: MediaSort(.rating, ascending: false))
        XCTAssertEqual(p.smartBinItems(smart).map(\.name), ["Song", "Beach wide"])
        try p.setRating(5, of: [ids["b"]!])
        XCTAssertEqual(p.smartBinItems(smart).map(\.name), ["beach close", "Song", "Beach wide"])
        f.minRating = 5
        try p.updateSmartBin(smart, filter: f)
        XCTAssertEqual(p.smartBinItems(smart).count, 2)
        XCTAssertEqual(p.smartBinItems(UUID()), [])
        XCTAssertThrowsError(try p.updateSmartBin(UUID(), filter: f))
    }

    func testSorting() throws {
        var (p, ids) = try searchProject()
        p.setDetails(MediaDetails(added: Date(timeIntervalSince1970: 300), created: Date(timeIntervalSince1970: 1)), of: ids["a"]!)
        p.setDetails(MediaDetails(added: Date(timeIntervalSince1970: 100), created: Date(timeIntervalSince1970: 9)), of: ids["c"]!)
        let all = MediaFilter(categories: [.video, .audio])
        func names(_ key: MediaSortKey, _ up: Bool = true) -> [String] {
            p.panelItems(matching: all, sortedBy: MediaSort(key, ascending: up)).map(\.name)
        }
        XCTAssertEqual(names(.name), ["beach close", "Beach wide", "Song"])
        XCTAssertEqual(names(.name, false), ["Song", "Beach wide", "beach close"])
        XCTAssertEqual(names(.duration), ["beach close", "Beach wide", "Song"])
        // Without a date: first, in the order they came.
        XCTAssertEqual(names(.dateAdded), ["beach close", "Song", "Beach wide"])
        XCTAssertEqual(names(.created), ["beach close", "Beach wide", "Song"])
        XCTAssertEqual(names(.kind), ["beach close", "Beach wide", "Song"])
        XCTAssertEqual(names(.resolution, false), ["Beach wide", "beach close", "Song"])
        XCTAssertEqual(names(.frameRate), ["Song", "beach close", "Beach wide"])
        _ = try p.insert(media: ids["c"]!, inTrack: p.audioTracks[0].id, at: .zero)
        XCTAssertEqual(names(.usage, false).first, "Song")
        try p.setLabel(.violet, of: [ids["c"]!])
        XCTAssertEqual(names(.label).first, "Song")
        // Numbers in names sort as numbers.
        var q = Project(name: "n")
        q.media = ["Shot 10", "Shot 2", "shot 1"].map { MediaItem(name: $0, kind: .audio, fileName: $0, duration: s(1)) }
        XCTAssertEqual(q.panelItems(matching: .all).map(\.name), ["shot 1", "Shot 2", "Shot 10"])
    }

    func testPanelItemsDescribeMediaAndSubclips() throws {
        var (p, ids) = try searchProject()
        p.setDetails(MediaDetails(added: Date(timeIntervalSince1970: 7), videoCodec: "HEVC"), of: ids["a"]!)
        let sub = try p.makeSubclip(of: ids["a"]!, range: TimeRange(start: s(1), end: s(4)), name: "Wave")
        let item = try XCTUnwrap(p.panelItem(sub))
        XCTAssertTrue(item.isSubclip)
        XCTAssertEqual(item.mediaID, ids["a"])
        XCTAssertEqual(item.duration, s(3))
        XCTAssertEqual(item.sourceRange, TimeRange(start: s(1), end: s(4)))
        XCTAssertEqual(item.width, 3840)
        XCTAssertEqual(item.details?.videoCodec, "HEVC")
        XCTAssertNil(item.details?.added)
        XCTAssertEqual(item.order, p.media.count)
        XCTAssertEqual(p.panelItem(ids["gif"]!)?.category, .gif)
        XCTAssertEqual(p.panelItem(ids["title"]!)?.category, .graphic)
        XCTAssertEqual(p.panelItems(matching: MediaFilter(text: "subclip")).map(\.id), [sub])
        var f = MediaFilter(text: "wave"); f.includeSubclips = false
        XCTAssertEqual(p.panelItems(matching: f), [])
        XCTAssertNil(p.sourceRange(ofItem: ids["photo"]!))
    }

    // MARK: Archives, history, codecs

    func testTrimmedArchiveMovesSubclipsWithTheirMedia() throws {
        var (p, video, audio, _, v1, _) = makeProject()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.trimStart(p.tracks[0].clips[0].id, to: s(2))
        let inside = try p.makeSubclip(of: video, range: TimeRange(start: s(3), end: s(5)))
        let across = try p.makeSubclip(of: video, range: TimeRange(start: s(1), end: s(3)))
        let outside = try p.makeSubclip(of: video, range: TimeRange(start: .zero, end: s(1)))
        let ofUnused = try p.makeSubclip(of: audio)
        let trims = [video: MediaTrim(range: TimeRange(start: s(2), end: s(10)), fileName: "t.mov")]
        let t = p.trimmingMedia(trims)
        XCTAssertEqual(t.panel.subclip(inside)?.range, TimeRange(start: s(1), end: s(3)))
        XCTAssertEqual(t.panel.subclip(across)?.range, TimeRange(start: .zero, end: s(1)))
        XCTAssertNil(t.panel.subclip(outside))
        XCTAssertNil(t.panel.subclip(ofUnused))
        XCTAssertEqual(t.problems(), [])
    }

    func testAmendingHistoryReachesEveryStep() throws {
        let (p, video, _, _, v1, _) = makeProject()
        var h = History(p)
        try h.perform("Add") { _ = try $0.insert(media: video, inTrack: v1, at: .zero) }
        try h.perform("Bin") { _ = try $0.addBin(name: "X") }
        h.undo()
        let details = MediaDetails(videoCodec: "H.264")
        h.amendEverywhere { $0.setDetails(details, of: video) }
        XCTAssertEqual(h.project.panel.entry(video)?.details, details)
        h.redo()
        XCTAssertEqual(h.project.panel.entry(video)?.details, details)
        h.undo(); h.undo()
        XCTAssertEqual(h.project.panel.entry(video)?.details, details)
        XCTAssertFalse(h.canUndo)
    }

    func testCodecNames() {
        XCTAssertEqual(MediaCodecName.name(fourCC: "hvc1"), "HEVC")
        XCTAssertEqual(MediaCodecName.name(fourCC: "apch"), "ProRes 422 HQ")
        XCTAssertEqual(MediaCodecName.name(code: 0x6176_6331), "H.264")   // 'avc1'
        XCTAssertEqual(MediaCodecName.name(code: 0x6161_6320), "AAC")     // 'aac '
        XCTAssertEqual(MediaCodecName.name(fourCC: "xyz "), "xyz")
    }

    func testEditsInsideANestedSequenceKeepThePanel() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.nest(clipIDs: [clip.id])
        let seq = p.nested[0].id
        var view = try XCTUnwrap(p.focused(on: seq))
        let bin = try view.addBin(name: "Inside")
        let sub = try view.makeSubclip(of: video, range: TimeRange(start: .zero, end: s(1)))
        _ = try view.insert(item: sub, inTrack: view.tracks[0].id, at: s(20), linkSound: false)
        p.absorb(view)
        XCTAssertNotNil(p.panel.bin(bin))
        XCTAssertEqual(p.usageCount(sub), 2)
        XCTAssertEqual(p.problems(), [])
    }
}

final class UnusedMediaAgreementTests: XCTestCase {
    /// "Remove unused media" and archives must agree on what's used: every timeline counts, multicam angles too.
    func testRemoveUnusedAndArchiveAgreeOnEveryTimeline() throws {
        var (p, video, audio, image, v1, _) = makeProject()
        let second = MediaItem(name: "cam2", kind: .video, fileName: "cam2.mov", duration: s(10), width: 1920,
                               height: 1080, frameRate: .fps30, hasAudio: true)
        let spare = MediaItem(name: "spare", kind: .video, fileName: "spare.mov", duration: s(10), width: 1920,
                              height: 1080, frameRate: .fps30)
        p.media += [second, spare]
        // The image is only inside a compound clip; video and cam2 only inside a multicam sequence.
        let still = try p.insert(media: image, inTrack: v1, at: .zero)
        try p.nest(clipIDs: [still.id])
        let multicam = try p.createMulticam(media: [video, second.id], sync: .start)
        _ = try p.insert(media: multicam, inTrack: v1, at: s(20))
        let used = p.mediaUsedAnywhere
        let unused = Set(p.unusedMedia.map(\.id))
        XCTAssertTrue(used.isDisjoint(with: unused))
        for id in [video, second.id, image, multicam] { XCTAssertTrue(used.contains(id)) }
        XCTAssertEqual(unused, [audio, spare.id])
        // The archive leaves out exactly the unused files.
        let archived = Set(p.trimmingMedia([:]).media.map(\.id))
        XCTAssertEqual(Set(p.media.map(\.id)).subtracting(archived), unused)
        // Removing unused media keeps everything any timeline shows.
        var removed = p
        XCTAssertEqual(Set(removed.removeUnusedMedia().map(\.id)), unused)
        XCTAssertEqual(Set(removed.media.map(\.id)), archived)
    }
}
