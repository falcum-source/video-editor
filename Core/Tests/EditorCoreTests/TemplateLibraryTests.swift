import XCTest
@testable import EditorCore

final class TemplateLibraryTests: XCTestCase {
    /// A frame in pixels for each layout.
    private func frame(_ aspect: TemplateAspect) -> (w: Double, h: Double) {
        switch aspect {
        case .landscape: return (1920, 1080)
        case .portrait: return (1080, 1920)
        case .square: return (1080, 1080)
        }
    }

    private func project(_ aspect: TemplateAspect) -> Project {
        var p = makeProject().0
        let f = frame(aspect)
        p.settings.width = Int(f.w); p.settings.height = Int(f.h)
        return p
    }

    /// Every field set to words of its own.
    private func marked(_ template: GraphicTemplate, _ word: (Int) -> String) -> TemplateOptions {
        var o = TemplateOptions.defaults(for: template)
        for (i, field) in template.fields.enumerated() { o[field: field.id] = word(i) }
        return o
    }

    // MARK: The library

    func testCategoriesTagsAndFields() {
        XCTAssertGreaterThanOrEqual(GraphicTemplate.allCases.count, 36)
        XCTAssertEqual(Set(GraphicTemplate.allCases.map(\.title)).count, GraphicTemplate.allCases.count)
        for category in TemplateCategory.allCases {
            XCTAssertFalse(GraphicTemplate.all(in: category).isEmpty, category.rawValue)
            XCTAssertFalse(category.title.isEmpty)
        }
        XCTAssertEqual(TemplateCategory.allCases.map { GraphicTemplate.all(in: $0).count }.reduce(0, +),
                       GraphicTemplate.allCases.count)
        for t in GraphicTemplate.allCases {
            XCTAssertFalse(t.tags.isEmpty, t.rawValue)
            XCTAssertEqual(Set(t.fields.map(\.id)).count, t.fields.count, t.rawValue)
            XCTAssertTrue(t.fields.allSatisfy { !$0.title.isEmpty }, t.rawValue)
            let d = TemplateOptions.defaults(for: t)
            XCTAssertEqual(d.accent, t.defaultAccent)
            for field in t.fields { XCTAssertEqual(d[field: field.id], field.defaultValue, "\(t) \(field.id)") }
            XCTAssertGreaterThan(t.referenceDuration, .zero)
        }
        // The first six keep their words.
        XCTAssertEqual(TemplateOptions.defaults(for: .lowerThird).text, "Your Name")
        XCTAssertEqual(TemplateOptions.defaults(for: .killFeed).detail, "Player2")
        XCTAssertEqual(TemplateOptions.defaults(for: .facecamFrame).text, "LIVE")
        XCTAssertEqual(TemplateAspect(ratio: 16.0 / 9), .landscape)
        XCTAssertEqual(TemplateAspect(ratio: 9.0 / 16), .portrait)
        XCTAssertEqual(TemplateAspect(ratio: 4.0 / 5), .square)
        XCTAssertEqual(TemplateAspect(ratio: .nan), .landscape)
        XCTAssertEqual(TemplateAspect.allCases.map(\.title), ["16:9", "9:16", "1:1"])
    }

    func testSearch() {
        XCTAssertEqual(GraphicTemplate.search(""), GraphicTemplate.allCases)
        XCTAssertEqual(GraphicTemplate.search("  ", in: .timers), GraphicTemplate.all(in: .timers))
        // Title words first.
        let lower = GraphicTemplate.search("lower")
        XCTAssertEqual(Set(lower.prefix(5)), Set(GraphicTemplate.all(in: .lowerThirds)))
        XCTAssertEqual(GraphicTemplate.search("LOWÉR third").count, 5)
        XCTAssertTrue(GraphicTemplate.search("kill").starts(with: [.killFeed, .killFeedStack]))
        XCTAssertEqual(GraphicTemplate.search("clutch"), [.punchTitle])
        XCTAssertEqual(GraphicTemplate.search("neon camera").first, .webcamNeon)
        XCTAssertTrue(GraphicTemplate.search("webcam").allSatisfy { $0.category == .frames })
        XCTAssertEqual(GraphicTemplate.search("count", in: .timers).first, .countdown)
        XCTAssertTrue(GraphicTemplate.search("subscribe").contains(.endScreen))
        XCTAssertEqual(GraphicTemplate.search("subscribe").first, .subscribeButton)
        XCTAssertEqual(GraphicTemplate.search("subscribe", in: .frames), [.endScreen])
        XCTAssertEqual(GraphicTemplate.search("nothing like this"), [])
        // By category name.
        XCTAssertTrue(GraphicTemplate.search("callouts").contains(.arrowCallout))
    }

    // MARK: Every template, every shape of frame

    func testEveryTemplateBuildsValidContentForEveryAspect() throws {
        let long = "Longer Player Name 123"
        for template in GraphicTemplate.allCases {
            for aspect in TemplateAspect.allCases {
                let f = frame(aspect)
                for options in [TemplateOptions.defaults(for: template), marked(template) { _ in long }] {
                    let label = "\(template) \(aspect) \(options.text)"
                    let duration = template.referenceDuration
                    let parts = template.parts(options, aspect: aspect.ratio, duration: duration)
                    XCTAssertFalse(parts.isEmpty, label)
                    let mid = Time(seconds: duration.seconds / 2)
                    for part in parts {
                        XCTAssertEqual(part.title, part.title.clamped(), label)
                        let ox = part.transform.x * f.w, oy = part.transform.y * f.h
                        if let g = part.graphic {
                            XCTAssertEqual(g, g.clamped(), "\(label) \(part.name): values out of range")
                            XCTAssertFalse(g.shapes.isEmpty && g.counter == nil, label)
                            for shape in g.shapes {
                                let s = shape.state(at: mid, clipProgress: 0.5, frameWidth: f.w, frameHeight: f.h)
                                let r = s.rotation * Double.pi / 180
                                let hw = abs(s.width / 2 * cos(r)) + abs(s.height / 2 * sin(r))
                                let hh = abs(s.width / 2 * sin(r)) + abs(s.height / 2 * cos(r))
                                let x = s.centerX + ox, y = s.centerY + oy
                                let slack = 2.0
                                XCTAssertGreaterThanOrEqual(x - hw, -slack, "\(label) \(part.name) \(shape.kind) left")
                                XCTAssertLessThanOrEqual(x + hw, f.w + slack, "\(label) \(part.name) \(shape.kind) right")
                                XCTAssertGreaterThanOrEqual(y - hh, -slack, "\(label) \(part.name) \(shape.kind) top")
                                XCTAssertLessThanOrEqual(y + hh, f.h + slack, "\(label) \(part.name) \(shape.kind) bottom")
                                XCTAssertGreaterThan(s.opacity, 0.1, "\(label) \(part.name) shows in the middle")
                            }
                        }
                        let words = part.title.displayText
                        if !words.isEmpty {
                            // Words fit the frame (by the same estimate the layout uses) and sit inside it.
                            let width = TemplateCanvas.textWidth(words, size: part.title.size * f.h)
                            XCTAssertLessThanOrEqual(width, f.w * 1.001, "\(label) \(part.name) too wide")
                            XCTAssertGreaterThanOrEqual(f.w / 2 + ox - width / 2, -f.w * 0.01, "\(label) \(part.name)")
                            XCTAssertLessThanOrEqual(f.w / 2 + ox + width / 2, f.w * 1.01, "\(label) \(part.name)")
                            XCTAssertTrue((0...f.h).contains(f.h / 2 + oy), "\(label) \(part.name)")
                        }
                    }
                }
                // Placed in a project of that shape: ordinary, sound clips.
                var p = project(aspect)
                let ids = try p.addTemplate(template, at: .zero, duration: Time(seconds: 4))
                XCTAssertFalse(ids.isEmpty)
                XCTAssertEqual(p.problems(), [], "\(template) \(aspect)")
                XCTAssertEqual(p.graphicProblems(), [], "\(template) \(aspect)")
            }
        }
    }

    func testTheLayoutFollowsTheFrame() {
        // The like/comment/subscribe pills sit in a row on a wide frame and one above the other on a tall one.
        let wide = GraphicTemplate.likeSubscribeBar.parts(TemplateOptions.defaults(for: .likeSubscribeBar))
        let tall = GraphicTemplate.likeSubscribeBar.parts(TemplateOptions.defaults(for: .likeSubscribeBar), aspect: 9.0 / 16)
        XCTAssertEqual(Set(wide.map(\.transform.y)).count, 1)
        XCTAssertEqual(Set(tall.map(\.transform.x)).count, 1)
        XCTAssertEqual(Set(tall.map(\.transform.y)).count, 3)
        // Lower thirds sit higher on a tall frame (clear of the apps' captions), and are as tall in pixels.
        func bar(_ aspect: TemplateAspect) -> (y: Double, h: Double) {
            let f = frame(aspect)
            let s = GraphicTemplate.lowerThird.parts(TemplateOptions(text: "A"), aspect: aspect.ratio)[0].graphic!.shapes[0]
                .state(at: Time(seconds: 2), clipProgress: 0, frameWidth: f.w, frameHeight: f.h)
            return ((s.centerY + s.height / 2) / f.h, s.height)
        }
        XCTAssertLessThan(bar(.portrait).y, 0.8)
        XCTAssertGreaterThan(bar(.landscape).y, 0.9)
        XCTAssertEqual(bar(.portrait).h, bar(.landscape).h, accuracy: 1e-6)
        XCTAssertEqual(bar(.square).h, bar(.landscape).h, accuracy: 1e-6)
        // A box grows with its words.
        func pill(_ words: String) -> Double {
            GraphicTemplate.subscribeButton.parts(TemplateOptions(text: words))[0].graphic!.shapes[0]
                .value(.width, at: Time(seconds: 2))
        }
        XCTAssertGreaterThan(pill("SUBSCRIBE TO THE CHANNEL"), pill("SUBSCRIBE"))
        // Long words get smaller to fit.
        let big = GraphicTemplate.punchTitle.parts(TemplateOptions(text: "GG"), aspect: 9.0 / 16)
        let small = GraphicTemplate.punchTitle.parts(TemplateOptions(text: "THAT WAS INCREDIBLE"), aspect: 9.0 / 16)
        XCTAssertLessThan(small.first { $0.field == "text" }!.title.size, big.first { $0.field == "text" }!.title.size)
        // The camera frame stays a 4:3 picture in pixels on every frame.
        for aspect in TemplateAspect.allCases {
            let f = frame(aspect)
            let s = GraphicTemplate.facecamFrame.parts(TemplateOptions(), aspect: aspect.ratio)[0].graphic!.shapes[0]
                .state(at: Time(seconds: 2), clipProgress: 0, frameWidth: f.w, frameHeight: f.h)
            XCTAssertEqual(s.width / s.height, 4.0 / 3, accuracy: 1e-6, "\(aspect)")
        }
    }

    func testEveryFieldIsShown() {
        for template in GraphicTemplate.allCases {
            let options = marked(template) { "Mark\($0)x" }
            let parts = template.parts(options)
            for (i, field) in template.fields.enumerated() {
                let mark = "Mark\(i)x"
                let showing = parts.filter {
                    $0.title.text.contains(mark) || ($0.graphic?.counter.map { $0.prefix.contains(mark) } ?? false)
                }
                XCTAssertFalse(showing.isEmpty, "\(template) \(field.id)")
                XCTAssertTrue(showing.allSatisfy { $0.field == field.id }, "\(template) \(field.id)")
            }
            // An empty field shows nothing (no empty word clips).
            var empty = options
            for field in template.fields { empty[field: field.id] = "" }
            XCTAssertTrue(template.parts(empty).allSatisfy { $0.graphic != nil || !$0.title.text.isEmpty }, "\(template)")
        }
        // Fields not given show their own words; "text" and "detail" show what is given, even nothing.
        let card = GraphicTemplate.playerCard.parts(TemplateOptions(text: "Ace"))
        XCTAssertTrue(card.contains { $0.title.text == "24 / 3 / 7" })
        XCTAssertFalse(card.contains { $0.field == "detail" })
        // The timer's label goes before its clock.
        let timer = GraphicTemplate.countUpTimer.parts(TemplateOptions(text: "RUN"))[0].graphic!.counter!
        XCTAssertEqual(timer.text(atClipTime: Time(seconds: 65), clipDuration: Time(seconds: 100)), "RUN 1:05")
        // A long chat message is broken into lines that fit its bubble.
        let chat = GraphicTemplate.chatBubble.parts(TemplateOptions(text: "a", detail: String(repeating: "words ", count: 20)))
        XCTAssertGreaterThan(chat.first { $0.field == "detail" }!.title.text.split(separator: "\n").count, 1)
    }

    // MARK: Saving

    func testOptionsAndPartsRoundTrip() throws {
        var o = TemplateOptions.defaults(for: .scoreboard)
        o.secondary = RGBA(0.1, 0.2, 0.3)
        o[field: "score1"] = "12"
        let back = try JSONDecoder().decode(TemplateOptions.self, from: JSONEncoder().encode(o))
        XCTAssertEqual(back, o)
        XCTAssertEqual(back[field: "score1"], "12")
        // Options saved before the second colour and the other fields.
        let old = #"{"text":"Hi","detail":"","accent":{"red":1,"green":0,"blue":0,"alpha":1},"fontName":"X"}"#
        let decoded = try JSONDecoder().decode(TemplateOptions.self, from: Data(old.utf8))
        XCTAssertEqual(decoded, TemplateOptions(text: "Hi", accent: RGBA(1, 0, 0), fontName: "X"))
        XCTAssertNil(decoded.secondary)
        XCTAssertEqual(try JSONDecoder().decode([GraphicTemplate].self, from: JSONEncoder().encode(GraphicTemplate.allCases)),
                       GraphicTemplate.allCases)
        for template in GraphicTemplate.allCases {
            for aspect in TemplateAspect.allCases {
                for part in template.parts(TemplateOptions.defaults(for: template), aspect: aspect.ratio) {
                    let title = try JSONDecoder().decode(TitleContent.self, from: JSONEncoder().encode(part.title))
                    XCTAssertEqual(title, part.title, "\(template)")
                    if let g = part.graphic {
                        let graphic = try JSONDecoder().decode(GraphicContent.self, from: JSONEncoder().encode(g))
                        XCTAssertEqual(graphic, g, "\(template)")
                    }
                }
            }
            // On the timeline, saved and opened again.
            var p = project(.landscape)
            _ = try p.addTemplate(template, at: .zero)
            let opened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
            XCTAssertEqual(opened, p, "\(template)")
        }
    }

    // MARK: Length

    private func keyTimes(_ parts: [TemplatePart]) -> [Double] {
        parts.compactMap(\.graphic).flatMap(\.shapes).flatMap { $0.parameters.values.flatMap(\.keyframes) }
            .map(\.time.seconds)
    }

    func testDurationsScaleTheMoves() throws {
        for template in GraphicTemplate.allCases {
            let options = TemplateOptions.defaults(for: template)
            let d = template.referenceDuration
            for factor in [0.25, 0.5, 1, 2, 4] {
                let length = d.scaled(by: factor)
                let parts = template.parts(options, duration: length)
                for t in keyTimes(parts) {
                    XCTAssertTrue((0...length.seconds + 1e-6).contains(t), "\(template) ×\(factor): key at \(t)")
                }
                for part in parts where part.title.animation.isAnimated {
                    let a = part.title.animation
                    XCTAssertLessThanOrEqual((a.inDuration + a.outDuration).seconds, length.seconds + 1e-6, "\(template)")
                }
            }
            let normal = template.parts(options, duration: d)
            let long = template.parts(options, duration: d.scaled(by: 2))
            let short = template.parts(options, duration: d.scaled(by: 0.5))
            for (i, part) in normal.enumerated() where part.title.animation.inStyle != .none {
                XCTAssertEqual(long[i].title.animation.inDuration.seconds, part.title.animation.inDuration.seconds * 2,
                               accuracy: 1e-6, "\(template) \(part.name)")
                XCTAssertEqual(short[i].title.animation.inDuration.seconds, part.title.animation.inDuration.seconds / 2,
                               accuracy: 1e-6, "\(template) \(part.name)")
            }
            // The first moves take twice as long in a template twice as long (beats on the clock excepted).
            guard ![.countdown321, .liveBadge].contains(template) else { continue }
            let first = keyTimes(normal).filter { $0 > 0 }.min()
            let firstLong = keyTimes(long).filter { $0 > 0 }.min()
            if let first, let firstLong {
                XCTAssertEqual(firstLong, first * 2, accuracy: 1e-6, "\(template)")
            }
            // Something goes out at the very end.
            if !keyTimes(normal).isEmpty, template != .progressBar {
                XCTAssertEqual(keyTimes(normal).max()!, d.seconds, accuracy: 1e-6, "\(template)")
            }
        }
        // Beats every second for the 3-2-1, whatever its length.
        let ring = GraphicTemplate.countdown321.parts(TemplateOptions(), duration: Time(seconds: 5))[0].graphic!.shapes[0]
        XCTAssertEqual(ring.parameters["width"]?.keyframes.count, 10)
        // Placed with a length, the template's moves follow it.
        var p = project(.landscape)
        let ids = try p.addTemplate(.lowerThird, at: .zero, duration: Time(seconds: 10))
        XCTAssertEqual(p.clip(ids[1])!.title!.animation.inDuration.seconds, 0.7, accuracy: 1e-6)
    }

    // MARK: Effect presets

    func testEffectPresetPack() throws {
        XCTAssertGreaterThanOrEqual(EffectPreset.gamingPack.count, 20)
        XCTAssertEqual(EffectPreset.builtIn.count, 9 + EffectPreset.gamingPack.count)
        XCTAssertEqual(Set(EffectPreset.builtIn.map(\.id)).count, EffectPreset.builtIn.count)
        XCTAssertEqual(Set(EffectPreset.builtIn.map(\.name)).count, EffectPreset.builtIn.count)
        for preset in EffectPreset.builtIn {
            XCTAssertFalse(preset.items.isEmpty, preset.id)
            for item in preset.items {
                XCTAssertNotEqual(item.kind, .unsupported)
                for (key, value) in item.values {
                    let p = item.kind.parameter(key)
                    XCTAssertNotNil(p, "\(preset.id) \(item.kind) \(key)")
                    if let p { XCTAssertTrue(p.range.contains(value), "\(preset.id) \(key) \(value)") }
                }
                for (key, keys) in item.keyframes {
                    let p = item.kind.parameter(key)
                    XCTAssertNotNil(p, "\(preset.id) \(item.kind) \(key)")
                    XCTAssertFalse(keys.isEmpty)
                    XCTAssertEqual(keys.map(\.offset), keys.map(\.offset).sorted(), preset.id)
                    if let p { XCTAssertTrue(keys.allSatisfy { p.range.contains($0.value) }, "\(preset.id) \(key)") }
                }
            }
            XCTAssertNotNil(ActionSpec.find("effects.preset.\(preset.id)"), preset.id)
            let back = try JSONDecoder().decode(EffectPreset.self, from: JSONEncoder().encode(preset))
            XCTAssertEqual(back, preset)

            // On a video clip and on a title.
            var (p, video, _, _, v1, _) = makeProject()
            let clip = try p.append(media: video, toTrack: v1)
            let made = try p.applyEffectPreset(preset, to: clip.id, at: s(5))
            XCTAssertEqual(made.count, preset.items.count)
            XCTAssertEqual(p.clip(clip.id)!.effects.count, preset.items.count, preset.id)
            XCTAssertEqual(p.clip(clip.id)!.speedRamp != nil, preset.speedRamp != nil, preset.id)
            XCTAssertEqual(p.problems(), [], preset.id)
            let title = try p.insertTitle(TitleContent(text: "T"), inTrack: v1, at: s(20))
            _ = try p.applyEffectPreset(preset, to: title.id, at: s(20))
            XCTAssertNil(p.clip(title.id)!.speedRamp)
            XCTAssertEqual(p.problems(), [], preset.id)
        }
        // Presets saved before speed ramps.
        let old = #"{"id":"x","name":"X","items":[{"kind":"flash","values":{},"keyframes":{}}]}"#
        let preset = try JSONDecoder().decode(EffectPreset.self, from: Data(old.utf8))
        XCTAssertNil(preset.speedRamp)
        XCTAssertFalse(preset.isTimed)
        XCTAssertTrue(EffectPreset.builtIn("slowMoCinematic")!.isTimed)
    }

    func testSlowMoPunchSlowsAroundTheHit() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.applyEffectPreset(EffectPreset.builtIn("slowMoPunch")!, to: clip.id, at: s(5))
        let after = p.clip(clip.id)!
        // The punch's first keyframe is on the media moment the clip slows around: where it plays slowest.
        let punch = after.effects[0].parameters["amount"]!.keyframes[0].time
        let slowest = stride(from: 0.0, to: after.duration.seconds, by: 0.05).min {
            after.speed(atClipTime: Time(seconds: $0)) < after.speed(atClipTime: Time(seconds: $1))
        }!
        XCTAssertEqual(after.sourceTime(at: after.start + Time(seconds: slowest)).seconds, punch.seconds, accuracy: 0.3)
        XCTAssertEqual(p.problems(), [])
    }
}
