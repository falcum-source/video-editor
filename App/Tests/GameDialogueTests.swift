import EditorCore
import XCTest
@testable import Editor

final class GameDialogueTests: XCTestCase {
    private let style = GameDialogue.preset.style
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }
    private func word(_ text: String, _ start: Double, _ speaker: Int? = 0,
                      duration: Double = 0.1) -> TranscribedWord {
        TranscribedWord(text: text, start: t(start), duration: t(duration), speaker: speaker)
    }

    func testPhrasesKeepPunctuationAndSplitAtVoiceChanges() throws {
        let words = [word("Déjà", 0), word("vu...", 0.2), word("Leavin'", 0.5), word("now!?", 0.8, 1),
                     word("one   two\nthree four", 1.2, 1, duration: 0.8), word("Oh", 3, nil)]
        let lines = GameDialogue.lines(words, style: style, frameRate: .fps60)
        XCTAssertEqual(lines.prefix(3).map(\.text), ["Déjà vu...", "Leavin'", "now!?"])
        XCTAssertEqual(lines.flatMap(\.words).map(\.text),
                       ["Déjà", "vu...", "Leavin'", "now!?", "one", "two", "three", "four", "Oh"])
        XCTAssertTrue(lines.allSatisfy { !$0.text.contains("\n") && (1...3).contains($0.words.count) })
        XCTAssertEqual(lines[0].range.end, t(0.5))
        XCTAssertEqual(lines[1].range.end, t(0.8))
        XCTAssertEqual(lines.dropLast().last?.range.end, t(2.5))
        XCTAssertEqual(lines.last?.range.start, t(3))
        XCTAssertEqual(lines.last?.range.end, t(3.6))
        XCTAssertTrue(GameDialogue.lines([], style: style, frameRate: .fps60).isEmpty)
    }

    func testSpeakerInkAndCutsSurviveSaveAndReopen() throws {
        var project = Project(name: "Voices")
        var style = style
        let custom = RGBA(0.2, 0.7, 0.5)
        style.speakerStyles.append(CaptionSpeakerStyle(speaker: 8, color: custom))
        let words = [word("Red.", 0), word("Cyan.", 0.3, 1), word("Custom.", 2.5, 8), word("Unknown.", 4, nil)]
        let lines = GameDialogue.lines(words, style: style, frameRate: project.settings.frameRate)
        let id = try CaptionTimelineBounds.add(lines, style: style, to: &project)
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        let clips = try XCTUnwrap(saved.track(id)).clips
        XCTAssertEqual(clips.count, 4)
        let titles = clips.compactMap(\.title)
        XCTAssertEqual(titles.map(\.displayText), ["RED.", "CYAN.", "CUSTOM.", "UNKNOWN."])
        XCTAssertEqual(titles.map(\.outline), [GameDialogue.palette[0], GameDialogue.palette[1], custom, GameDialogue.palette[0]])
        XCTAssertEqual(titles.map { $0.animation.outStyle }, [.none, .fade, .fade, .fade])
        XCTAssertEqual(titles.map(GameDialogue.glows), [false, true, false, false])
        XCTAssertTrue(titles.allSatisfy { GameDialogue.matches($0) && $0.color == .white && $0.background == .clear })
        XCTAssertTrue(clips.allSatisfy { $0.transform.x == 0 && $0.transform.y == 0.30 })
        XCTAssertEqual(GameDialogue.color(for: Int.min), GameDialogue.palette[0])
        XCTAssertEqual(GameDialogue.color(for: 7), GameDialogue.palette[1])
        XCTAssertEqual(GameDialogue.primary(in: TitleContent(words: [
            TitleWord(text: "Yes.", start: .zero, duration: t(0.1), speaker: 5),
            TitleWord(text: "No.", start: t(0.2), duration: t(0.1), speaker: 1)
        ])), 5)
    }

    func testTheSharedDialoguePresetAppearsOnceAndOldCyanStillGlows() {
        let dialogue = CaptionStyle.presets.filter { GameDialogue.matches($0.style.title) }
        XCTAssertEqual(dialogue, [CaptionStyle.gameDialogue])
        XCTAssertEqual(GameDialogue.palette, CaptionStyle.speakerOutlines)
        var legacy = GameDialogue.title(for: 1)
        legacy.animation.inStyle = .wordPop
        legacy.extrude = nil
        legacy.glow = nil
        legacy.outline = RGBA(25 / 255, 200 / 255, 230 / 255)
        legacy.shadowOffsetX = 0.05
        legacy.shadowOffsetY = 0.05
        legacy.shadowRadius = 0
        XCTAssertTrue(GameDialogue.glows(legacy))
    }

    func testSharedStyleAndSavedTitlesUseTheSameSpeakerInk() throws {
        let reopened = try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(style))
        XCTAssertTrue(reopened.followSpeaker)
        let words = GameDialogue.palette.indices.map { word("Hello.", Double($0), $0) }
        let lines = GameDialogue.lines(words, style: reopened, frameRate: .fps60)
        var project = Project(name: "Shared colours")
        let track = try CaptionTimelineBounds.add(lines, style: reopened, to: &project)
        let titles = try XCTUnwrap(project.track(track)).clips.compactMap(\.title)
        XCTAssertEqual(titles.count, words.count)
        for (i, title) in titles.enumerated() {
            let shared = reopened.look(for: i).title
            XCTAssertEqual(shared.color, .white)
            XCTAssertEqual(shared.outline, GameDialogue.palette[i])
            XCTAssertEqual(shared.extrude, CaptionSpeakerStyle.extrusion(of: GameDialogue.palette[i]))
            XCTAssertEqual(title.animation.inStyle, .wordSnap)
            XCTAssertEqual(title.extrude, shared.extrude)
            XCTAssertEqual(title.glow, shared.glow)
            XCTAssertEqual(title.shadow, shared.shadow)
            XCTAssertEqual(title.shadowRadius, shared.shadowRadius)
            XCTAssertEqual(title.glowRadius, shared.glowRadius)
            XCTAssertEqual(GameDialogue.title(for: i).shadow, shared.shadow)
            XCTAssertEqual(title.glow != nil, i == 1)
            XCTAssertEqual(title.extrudeOffsetX, 0.05)
            XCTAssertEqual(title.extrudeOffsetY, 0.05)
        }
    }

    func testLegacyDialogueKeepsItsOwnDepthAndOnlyCyanGlows() {
        var title = GameDialogue.title(for: 1)
        title.animation.inStyle = .wordPop
        title.extrude = nil
        title.glow = nil
        title.shadow = GameDialogue.palette[1].mixed(with: .black, amount: 0.55)
        title.shadowOffsetX = 0.05
        title.shadowOffsetY = 0.05
        title.shadowRadius = 0
        XCTAssertTrue(GameDialogue.matches(title))
        XCTAssertTrue(GameDialogue.glows(title))
        GameDialogue.apply(GameDialogue.palette[0], to: &title)
        XCTAssertFalse(GameDialogue.glows(title))
        XCTAssertNil(title.extrude)
        XCTAssertEqual(title.shadow, GameDialogue.palette[0].mixed(with: .black, amount: 0.55))
    }

    func testOnsetPopBuildUpCutAndFade() throws {
        var title = GameDialogue.title(for: 1)
        title.text = "OH DÉJÀ VU..."
        title.words = [TitleWord(text: "Oh", start: .zero, duration: t(0.1)),
                       TitleWord(text: "Déjà", start: t(0.2), duration: t(0.2)),
                       TitleWord(text: "vu...", start: t(0.45), duration: t(0.05))]
        func at(_ seconds: Double) -> TitleFrameState {
            GameDialogue.frame(title, at: t(seconds), clipDuration: t(1))
        }
        XCTAssertEqual(at(0).words.map(\.opacity), [1, 0, 0])
        XCTAssertEqual(at(0).words[0].scale, 1.05)
        XCTAssertEqual(at(0).words[0].blur, 1)
        XCTAssertEqual(at(0.04).words[0].blur, 0)
        XCTAssertEqual(at(0.2).words.map(\.blur), [0, 1, 0])
        for step in 0..<120 {
            let when = Double(step) / 120
            XCTAssertEqual(at(when), title.layout(at: t(when), clipDuration: t(1)))
        }
        XCTAssertGreaterThan(at(0.02).words[0].scale, 1)
        XCTAssertEqual(at(0.04).words[0].scale, 1)
        XCTAssertEqual(at(0.199).words.map(\.opacity), [1, 0, 0])
        XCTAssertEqual(at(0.2).words.map(\.opacity), [1, 1, 0])
        XCTAssertEqual(at(0.2).words[1].scale, 1.05)
        XCTAssertEqual(at(0.45).words.map(\.opacity), [1, 1, 1])
        XCTAssertEqual(at(0.875).opacity, 0.5, accuracy: 1e-8)
        title.animation.outStyle = .none
        XCTAssertEqual(at(0.999).opacity, 1)
        let trim = GameDialogue.frame(title, at: .zero, clipDuration: t(0.55), wordClockOffset: t(0.45))
        XCTAssertEqual(trim.words.map(\.scale), [1, 1, 1.05])
        title.text = "Typed again"
        XCTAssertEqual(at(0).words.map(\.opacity), [1, 0])
        XCTAssertEqual(at(0.5).words.map(\.opacity), [1, 1])
    }

    func testClosingWordsOnOneFrameAndRemainderOfTheEditStayVisible() throws {
        for rate in [FrameRate.fps60, .ntsc30, .fps24] {
            var project = Project(name: "Last frame")
            project.settings.frameRate = rate
            let end = rate.time(ofFrame: 101)
            let item = MediaItem(name: "Closing", kind: .audio, fileName: "closing.m4a", duration: end, hasAudio: true)
            project.media = [item]
            _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
            let request = CaptionGeneration(project: project, path: [], style: style, previous: [], files: nil)
            let words = [word("Early.", 0), word("Almost!", end.seconds - 0.005, 0, duration: 0.003),
                         word("There!", end.seconds - 0.002, 1, duration: 0.002)]
            let result = try request.prepare(heard: words)
            XCTAssertEqual(result.project.duration, end)
            let id = try XCTUnwrap(result.newTrackID)
            let clips = try XCTUnwrap(result.project.track(id)).clips
            XCTAssertEqual(clips.first?.start, .zero)
            XCTAssertEqual(clips.count, 2)
            let last = try XCTUnwrap(clips.last)
            XCTAssertEqual(last.duration, rate.frame)
            XCTAssertEqual(CaptionTimelineBounds.drawingTitle(for: last, frame: rate.frame), last.title)
            let title = try XCTUnwrap(last.title)
            XCTAssertEqual(title.words.map(\.speaker), [0, 1])
            XCTAssertEqual(title.words.map { last.start + $0.start }, words.suffix(2).map(\.start))
            let frame = GameDialogue.frame(title, at: .zero, clipDuration: last.duration, frameDuration: rate.frame)
            XCTAssertEqual(frame.opacity, 1)
            XCTAssertEqual(frame.words.map(\.opacity), [1, 1])
            XCTAssertThrowsError(try CaptionGeneration(project: result.project, path: [], style: style,
                                                        previous: [], files: nil).prepare(heard: words))
        }
    }

    func testOtherCaptionPresetsAndOrdinaryWordPopRemainUnchanged() {
        let words = [word("How", 0.2), word("are", 0.4), word("you?", 0.55)]
        for preset in CaptionStyle.presets where preset.id != GameDialogue.preset.id {
            XCTAssertFalse(GameDialogue.matches(preset.style.title))
            XCTAssertEqual(GameDialogue.lines(words, style: preset.style, frameRate: .ntsc30),
                           Project.timedCaptionLines(words, style: preset.style, frameRate: .ntsc30))
            var title = preset.style.title
            title.text = "How are you?"
            XCTAssertEqual(GameDialogue.frame(title, at: t(0.1), clipDuration: t(1)),
                           title.layout(at: t(0.1), clipDuration: t(1)))
        }
    }
}
