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

    // MARK: Motion graphics controls

    func testStyleOptionsRoundTripAndOmitNeutralValues() throws {
        var o = TemplateOptions.defaults(for: .scoreboard)
        let keys = ["showBackground", "scale", "offsetX", "offsetY", "inSpeed", "outSpeed"]
        let original = try JSONEncoder().encode(o)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        for key in keys { XCTAssertNil(object[key], key) }
        let decoded = try JSONDecoder().decode(TemplateOptions.self, from: original)
        XCTAssertTrue(decoded.showBackground)
        XCTAssertEqual([decoded.scale, decoded.offsetX, decoded.offsetY, decoded.inSpeed, decoded.outSpeed],
                       [1, 0, 0, 1, 1])
        o.showBackground = false
        o.scale = 0.76
        o.offsetX = 0.25
        o.offsetY = -0.15
        o.inSpeed = 1.5
        o.outSpeed = 0.5
        o.fontName = "Georgia"
        XCTAssertEqual(try JSONDecoder().decode(TemplateOptions.self, from: JSONEncoder().encode(o)), o)
        var p = project(.portrait)
        let placed = try p.addTemplate(.scoreboard, options: o, at: s(1))
        let titles = placed.compactMap { p.clip($0)?.title }
        XCTAssertFalse(titles.isEmpty)
        XCTAssertTrue(titles.allSatisfy { $0.fontName == o.fontName })
        XCTAssertTrue(placed.allSatisfy { p.clip($0)?.transform.scale == o.scale })
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testEveryLayerUsesTheSameAnchorAndOffset() throws {
        for t in GraphicTemplate.allCases {
            for aspect in TemplateAspect.allCases {
                let plain = TemplateOptions.defaults(for: t)
                let old = t.parts(plain, aspect: aspect.ratio)
                var o = plain
                o.scale = 0.5
                let scaled = t.parts(o, aspect: aspect.ratio)
                o.offsetX = -0.12
                o.offsetY = 0.22
                let moved = t.parts(o, aspect: aspect.ratio)
                let first = try XCTUnwrap(old.first)
                let after = try XCTUnwrap(scaled.first)
                let x = after.transform.x - first.transform.x * 0.5
                let y = after.transform.y - first.transform.y * 0.5
                XCTAssertEqual(old.count, scaled.count)
                XCTAssertEqual(scaled.count, moved.count)
                for ((a, b), c) in zip(zip(old, scaled), moved) {
                    XCTAssertEqual(a.transform.scale * 0.5, b.transform.scale, accuracy: 1e-10, t.rawValue)
                    XCTAssertEqual(a.transform.x * 0.5 + x, b.transform.x, accuracy: 1e-10, t.rawValue)
                    XCTAssertEqual(a.transform.y * 0.5 + y, b.transform.y, accuracy: 1e-10, t.rawValue)
                    XCTAssertEqual(b.transform.x + o.offsetX, c.transform.x, accuracy: 1e-10, t.rawValue)
                    XCTAssertEqual(b.transform.y + o.offsetY, c.transform.y, accuracy: 1e-10, t.rawValue)
                    XCTAssertEqual(a.title, c.title)
                }
                if t == .lowerThird {
                    let canvas = TemplateCanvas(aspect: aspect.ratio)
                    XCTAssertEqual(x * 2, canvas.fx(canvas.safeLeft), accuracy: 1e-10)
                    XCTAssertEqual(y * 2, canvas.fy(canvas.safeBottom), accuracy: 1e-10)
                }
            }
        }
        var invalid = TemplateOptions.defaults(for: .introTitle)
        invalid.scale = .infinity
        invalid.offsetX = .nan
        invalid.offsetY = -.infinity
        invalid.inSpeed = .nan
        invalid.outSpeed = .infinity
        let actual = GraphicTemplate.introTitle.parts(invalid)
        let expected = GraphicTemplate.introTitle.parts(.defaults(for: .introTitle))
        XCTAssertEqual(actual.map(\.transform), expected.map(\.transform))
        XCTAssertEqual(actual.map(\.title), expected.map(\.title))
    }

    func testPlateSwitchPreservesFieldsAndCounters() throws {
        for t in GraphicTemplate.allCases {
            var o = marked(t) { "Name\($0)" }
            let full = t.parts(o)
            o.showBackground = false
            let bare = t.parts(o)
            XCTAssertFalse(bare.isEmpty, t.rawValue)
            XCTAssertEqual(full.compactMap(\.field), bare.compactMap(\.field), t.rawValue)
            XCTAssertEqual(full.compactMap { $0.graphic?.counter }, bare.compactMap { $0.graphic?.counter }, t.rawValue)
            XCTAssertTrue(bare.allSatisfy { !$0.title.text.isEmpty || $0.graphic != nil }, t.rawValue)
            let shapes = bare.compactMap(\.graphic).flatMap(\.shapes)
            if [.lowerThird, .chatBubble, .liveBadge, .quoteCard, .startingSoon, .endScreen].contains(t) {
                XCTAssertLessThan(shapes.count, full.compactMap(\.graphic).flatMap(\.shapes).count, t.rawValue)
            }
            if t == .progressBar { XCTAssertTrue(shapes.contains { $0.revealFollowsClip }) }
            if t == .countdown { XCTAssertNil(try XCTUnwrap(shapes.first).fill) }
            var p = project(.square)
            _ = try p.addTemplate(t, options: o, at: .zero, nest: true)
            XCTAssertEqual(p.problems(), [], t.rawValue)
        }
    }

    func testIndependentSpeedsAndRealTimeClocks() throws {
        for category in TemplateCategory.allCases {
            XCTAssertGreaterThanOrEqual(GraphicTemplate.all(in: category).count, 3)
        }
        for t in GraphicTemplate.allCases {
            let d = t.referenceDuration
            if (t.category == .timers && t != .countdown321) || t.category == .frames {
                XCTAssertNil(t.defaultDuration, t.rawValue)
            } else {
                XCTAssertTrue((3...6).contains(try XCTUnwrap(t.defaultDuration).seconds), t.rawValue)
            }
            var o = TemplateOptions.defaults(for: t)
            let normal = t.parts(o)
            o.inSpeed = 2
            o.outSpeed = 0.5
            let adjusted = t.parts(o)
            let a = normal.compactMap { $0.graphic?.counter }
            let b = adjusted.compactMap { $0.graphic?.counter }
            XCTAssertEqual(a, b)
            for (p, q) in zip(normal, adjusted) where p.title.animation.isAnimated {
                XCTAssertEqual(p.title.animation.inDuration.seconds / 2, q.title.animation.inDuration.seconds,
                               accuracy: 1e-6, t.rawValue)
                XCTAssertEqual(p.title.animation.outDuration.seconds * 2, q.title.animation.outDuration.seconds,
                               accuracy: 1e-6, t.rawValue)
            }
            if t != .countdown321 && t != .liveBadge {
                let first = try XCTUnwrap(keyTimes(normal).filter { $0 > 0 }.min(), t.rawValue)
                let fast = try XCTUnwrap(keyTimes(adjusted).filter { $0 > 0 }.min(), t.rawValue)
                XCTAssertEqual(fast, first / 2, accuracy: 1e-6, t.rawValue)
            }
            let long = t.parts(o, duration: s(3600))
            XCTAssertLessThan(keyTimes(long).count, 1400, t.rawValue)
            for clock in b {
                let reading = clock.text(atClipTime: s(1), clipDuration: d)
                XCTAssertNotEqual(reading, clock.text(atClipTime: s(2), clipDuration: d))
            }
        }
    }

    func testReadableBoundsAcrossSocialAndVideoFormats() {
        let options: [Double] = [9.0 / 16, 0.762, 0.8, 1, 4.0 / 3, 16.0 / 9, 2.39]
        for ratio in options {
            let canvas = TemplateCanvas(aspect: ratio)
            for t in GraphicTemplate.allCases {
                let wide = marked(t) { i in i == 0 ? "WWM 画面共有 🚀" : "Very Long Display Value" }
                for o in [TemplateOptions.defaults(for: t), wide] {
                    let p = t.parts(o, aspect: ratio)
                    for part in p where !part.title.text.isEmpty {
                        let description = "\(t) \(ratio) \(part.title.text)"
                        let size = part.title.size * part.transform.scale / canvas.sh
                        let w = TemplateCanvas.textWidth(part.title.text, size: size)
                        let x = part.transform.x / canvas.sw
                        let y = part.transform.y / canvas.sh
                        XCTAssertGreaterThanOrEqual(x - w / 2, canvas.safeLeft - 0.003, description)
                        XCTAssertLessThanOrEqual(x + w / 2, canvas.safeRight + 0.003, description)
                        XCTAssertGreaterThanOrEqual(y - size / 2, canvas.safeTop - 0.003, description)
                        XCTAssertLessThanOrEqual(y + size / 2, canvas.safeBottom + 0.003, description)
                    }
                }
            }
        }
        XCTAssertGreaterThan(TemplateCanvas.textWidth("漢字", size: 1), 2)
        XCTAssertLessThan(TemplateCanvas.textWidth("👩‍💻", size: 1), 1.2)
        XCTAssertGreaterThan(TemplateCanvas.textWidth("WW", size: 1), TemplateCanvas.textWidth("ll", size: 1))
        let text = "One line\n\nAnother line"
        let p = GraphicTemplate.quoteCard.parts(TemplateOptions(text: text))
        XCTAssertEqual(p.first { $0.field == "text" }?.title.text, text)
    }

    func testProgressBarWithoutPlateShowsFinishedGradientOnASingleFrame() throws {
        var options = TemplateOptions.defaults(for: .progressBar)
        options.showBackground = false
        for aspect in TemplateAspect.allCases {
            let f = frame(aspect)
            for duration in [FrameRate(30_000, 1001).frame, s(0.1), s(3.5)] {
                let parts = GraphicTemplate.progressBar.parts(options, aspect: aspect.ratio, duration: duration)
                let shapes = parts.compactMap(\.graphic).flatMap(\.shapes)
                XCTAssertEqual(shapes.count, 1)
                let bar = try XCTUnwrap(shapes.first)
                XCTAssertNotNil(bar.gradient)
                for progress in [0.0, 0.25, 1.0] {
                    let state = bar.state(at: duration.scaled(by: progress), clipProgress: progress,
                                          frameWidth: f.w, frameHeight: f.h)
                    XCTAssertEqual(state.reveal, duration < s(0.1) ? 1 : progress)
                    XCTAssertEqual(state.width, f.w, accuracy: 1e-6)
                    XCTAssertGreaterThan(state.height * state.opacity, 0)
                }
            }
        }
    }

    func testCountdownRimFollowsDigitsOnFractionalAndNTSCClips() throws {
        let ntsc = FrameRate(30_000, 1001).frame.scaled(by: 90)
        for duration in [s(3.5), s(3), ntsc, s(0.2)] {
            var options = TemplateOptions.defaults(for: .countdown321)
            options.inSpeed = 2
            let parts = GraphicTemplate.countdown321.parts(options, aspect: 1, duration: duration)
            let graphic = try XCTUnwrap(parts.first?.graphic)
            let rim = try XCTUnwrap(graphic.shapes.first)
            let counter = try XCTUnwrap(graphic.counter)
            var beats: [Time] = []
            var t = duration - s(1)
            while t >= .zero {
                beats.insert(t, at: 0)
                t -= s(1)
            }
            if (beats.first ?? duration) >= s(0.1) { beats.insert(.zero, at: 0) }
            for key in ["width", "height"] {
                let keys = try XCTUnwrap(rim.parameters[key]?.keyframes)
                XCTAssertEqual(keys.filter { $0.easing == .overshoot }.map(\.time), beats)
                XCTAssertTrue(zip(keys, keys.dropFirst()).allSatisfy { $0.time < $1.time })
                XCTAssertLessThanOrEqual(try XCTUnwrap(keys.last).time, duration)
            }
            if duration == s(3.5) {
                let opening = rim.state(at: s(0.25), clipProgress: 0.25 / 3.5, frameWidth: 1000, frameHeight: 1000)
                XCTAssertEqual(opening.width, 410, accuracy: 1e-6)
            }
            for beat in beats {
                if beat > .zero {
                    XCTAssertNotEqual(counter.text(atClipTime: beat - Time(flicks: 1), clipDuration: duration),
                                      counter.text(atClipTime: beat, clipDuration: duration))
                }
                let state = rim.state(at: beat, clipProgress: beat.seconds / duration.seconds,
                                      frameWidth: 1000, frameHeight: 1000)
                XCTAssertEqual(state.width, 410 * 0.84, accuracy: 1e-6)
                XCTAssertEqual(state.height, state.width, accuracy: 1e-6)
            }
        }
    }

    func testOneFrameInsertsAreVisibleAndLongTimersStayInTime() throws {
        for t in GraphicTemplate.allCases {
            var p = project(.portrait)
            let oneFrame = p.settings.frameRate.frame
            let ids = try p.addTemplate(t, at: .zero, duration: oneFrame)
            for id in ids {
                let clip = try XCTUnwrap(p.clip(id))
                XCTAssertEqual(clip.duration, oneFrame)
                XCTAssertEqual(clip.title?.animation, TitleAnimation.none, t.rawValue)
                for shape in clip.graphic?.shapes ?? [] {
                    XCTAssertTrue(shape.parameters.values.allSatisfy { $0.keyframes.isEmpty }, t.rawValue)
                    let state = shape.state(at: .zero, clipProgress: 0, frameWidth: 1080, frameHeight: 1920)
                    XCTAssertGreaterThan(state.opacity, 0)
                    XCTAssertGreaterThan(state.width * state.reveal, 0, t.rawValue)
                }
            }
        }
        let timer = GraphicTemplate.startingSoon.parts(.defaults(for: .startingSoon), duration: s(5000))
        let clock = try XCTUnwrap(timer.compactMap { $0.graphic?.counter }.first)
        XCTAssertEqual(clock.text(atClipTime: s(4997.01), clipDuration: s(5000)), "0:03")
        XCTAssertEqual(clock.text(atClipTime: s(5000), clipDuration: s(5000)), "0:00")
    }

    func testBothEditableColoursAffectTheArtwork() {
        func palette(_ parts: [TemplatePart]) -> [RGBA] {
            var colors: [RGBA] = []
            for part in parts {
                if !part.title.text.isEmpty || part.graphic?.counter != nil { colors.append(part.title.color) }
                for shape in part.graphic?.shapes ?? [] {
                    if let fill = shape.fill { colors.append(fill) }
                    if let stroke = shape.stroke { colors.append(stroke) }
                    if let gradient = shape.gradient { colors.append(contentsOf: gradient.colors) }
                }
            }
            return colors
        }
        for t in GraphicTemplate.allCases {
            let d = TemplateOptions.defaults(for: t)
            let normal = palette(t.parts(d))
            var changed = d
            changed.accent = RGBA(0.55, 0.88, 0.38)
            XCTAssertNotEqual(normal, palette(t.parts(changed)), "Accent in \(t)")
            changed = d
            changed.secondary = RGBA(0.33, 0.14, 0.56)
            XCTAssertNotEqual(normal, palette(t.parts(changed)), "Second colour in \(t)")
        }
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
