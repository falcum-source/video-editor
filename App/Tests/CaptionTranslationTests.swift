import EditorCore
import Foundation
import XCTest
@testable import Editor

final class CaptionTranslationTests: XCTestCase {
    @MainActor
    func testLongTranslationUsesBoundedBatchesAndOriginalIDs() async throws {
        var p = Project(name: "Interview")
        let duration = Time(seconds: 1)
        let source = MediaItem(name: "Title", kind: .title, fileName: "", duration: .zero)
        p.media = [source]
        let clips = (0..<260).map { i in
            Clip(mediaID: source.id, start: Time(seconds: Double(i)), duration: duration,
                 title: TitleContent(text: "同じ\n👩🏽‍💻"))
        }
        let track = Track(kind: .video, name: "Captions", clips: clips)
        p.tracks = [track]
        let request = try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: track.id))
        var counts: [Int] = []
        let replies = try await request.collect(stillCurrent: { true }) { batch in
            counts.append(batch.count)
            return batch.indices.reversed().map { (batch[$0].id, "مَرْحَبًا \($0)") }
        }
        XCTAssertEqual(counts, [128, 128, 4])
        XCTAssertEqual(request.lines.first?.text, "同じ 👩🏽‍💻")
        for i in clips.indices { XCTAssertEqual(replies?[clips[i].id], "مَرْحَبًا \(i)") }

        let duplicate = try await request.collect(stillCurrent: { true }) { batch in
            var result = Array(batch)
            result[1] = result[0]
            return result
        }
        XCTAssertNil(duplicate)
        var open = true, calls = 0
        do {
            _ = try await request.collect(stillCurrent: { open }) { batch in
                calls += 1
                open = false
                return Array(batch)
            }
            XCTFail("A dismissed panel must discard the reply")
        } catch is CancellationError {}
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testAnUnrelatedEditDuringPlacementSurvivesWithoutAStaleUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var p = try store.create(name: "Original")
        let id = try p.addCaptions([(text: "Hi", range: TimeRange(start: .zero, duration: Time(seconds: 1)))])
        let request = try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: id))
        let clip = try XCTUnwrap(request.lines.first?.id)
        let model = EditorModel(project: p, store: store, exportOnly: true)
        defer { model.release() }
        var started = false
        let result = await model.finishCaptionTranslation(request, answers: [clip: "嗨"], language: "zh",
                                                         style: CaptionStyle(), hideSource: true, stillCurrent: {
            if started { _ = model.edit("Rename") { $0.name = "Updated" } }
            started = true
            return true
        })
        XCTAssertNil(result)
        XCTAssertEqual(model.project.name, "Updated")
        XCTAssertEqual(model.project.tracks, p.tracks)
        model.undo()
        XCTAssertEqual(model.project, p)
    }

    @MainActor
    func testStaleCancelledAndPartialRepliesCannotPublishPrivateWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var p = try store.create(name: "Talk")
        let id = try p.addCaptions(["Secret", "Hello", "Hidden"].enumerated().map {
            (text: $0.element, range: TimeRange(start: Time(seconds: Double($0.offset)), duration: Time(seconds: 1)))
        })
        let index = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[index].clips[2].isEnabled = false
        let model = EditorModel(project: p, store: store, exportOnly: true)
        defer { model.release() }
        let request = try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: id))
        XCTAssertEqual(request.lines.map(\.text), ["Secret", "Hello"])
        let first = p.tracks[index].clips[0].id, second = p.tracks[index].clips[1].id
        let answers = [first: "Privé", second: "Bonjour"]
        let partial = await model.finishCaptionTranslation(request, answers: [first: "Privé"], language: "fr", style: CaptionStyle())
        XCTAssertNil(partial)
        XCTAssertFalse(request.complete([first: "Privé", second: " "]))
        XCTAssertEqual(model.project, p)

        model.beginDrag()
        let job = Task { @MainActor in
            await model.finishCaptionTranslation(request, answers: answers, language: "fr", style: CaptionStyle())
        }
        await Task.yield()
        job.cancel()
        let cancelled = await job.value
        XCTAssertNil(cancelled)
        model.cancelDrag()
        XCTAssertEqual(model.project, p)

        XCTAssertTrue(model.edit("Mask caption") { $0.tracks[index].clips[0].title?.text = "S*****" })
        let masked = model.project
        let stale = await model.finishCaptionTranslation(request, answers: answers, language: "fr", style: CaptionStyle())
        XCTAssertNil(stale)
        XCTAssertEqual(model.project, masked)
        let refreshed = try XCTUnwrap(CaptionTranslationRequest(project: masked, trackID: id))
        let translated = await model.finishCaptionTranslation(refreshed, answers: [first: "S*****", second: "Bonjour"],
                                                               language: "fr", style: CaptionStyle())
        let track = try XCTUnwrap(model.project.track(try XCTUnwrap(translated)))
        XCTAssertEqual(track.clips.compactMap { $0.title?.text }, ["S*****", "Bonjour"])
        model.undo()
        XCTAssertEqual(model.project, masked)
    }

    @MainActor
    func testTranslatedTrackCanReplaceVisibleWordsWithoutChangingSourceOrTiming() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var p = try store.create(name: "Interview")
        let translated = ["مَرْحَبًا 🌍", "שָׁלוֹם", "cafe\u{301} 👩🏽‍💻", "शुक्रिया", "再见"]
        let id = try p.addCaptions(translated.indices.map {
            (text: "Line \($0)", range: TimeRange(start: Time(seconds: Double($0)), duration: Time(seconds: 1)))
        })
        let source = try XCTUnwrap(p.track(id))
        let answers = Dictionary(uniqueKeysWithValues: zip(source.clips.map(\.id), translated))
        let request = try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: id))
        XCTAssertTrue(request.canHideSource)
        let model = EditorModel(project: p, store: store, exportOnly: true)
        defer { model.release() }
        let stale = await model.finishCaptionTranslation(request, answers: answers, language: "ar",
                                                         style: CaptionStyle(), hideSource: true,
                                                         stillCurrent: { false })
        XCTAssertNil(stale)
        XCTAssertEqual(model.project, p)
        let newID = await model.finishCaptionTranslation(request, answers: answers, language: "ar",
                                                         style: CaptionStyle(), hideSource: true)
        let made = try XCTUnwrap(model.project.track(try XCTUnwrap(newID)))
        XCTAssertFalse(made.hidden)
        XCTAssertEqual(made.clips.map(\.range), source.clips.map(\.range))
        XCTAssertEqual(made.clips.compactMap { $0.title?.text }, translated)
        var hidden = source
        hidden.hidden = true
        XCTAssertEqual(model.project.track(id), hidden)
        let cues = CaptionExport.cues(in: model.project, options: SubtitleOptions(trackID: made.id))
        XCTAssertEqual(cues.map(\.text), translated)
        for format in [SubtitleFormat.srt, .webVTT, .plainText] {
            let file = SubtitleWriter.text(cues, format: format)
            for line in translated { XCTAssertTrue(file.contains(line)) }
        }
        model.undo()
        XCTAssertEqual(model.project, p)
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[i].locked = true
        XCTAssertFalse(try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: id)).canHideSource)
        p.tracks[i].locked = false
        p.tracks[i].clips[0].title?.text = " "
        XCTAssertFalse(try XCTUnwrap(CaptionTranslationRequest(project: p, trackID: id)).canHideSource)
    }
}
