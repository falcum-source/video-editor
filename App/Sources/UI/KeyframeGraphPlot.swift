import EditorCore
import SwiftUI

struct KeyframeGraphPlot: View {
    let model: EditorModel
    let clip: Clip
    private var clipID: UUID { clip.id }
    private var canEdit: Bool { !model.isDragging && KeyframeDragSession.isFocused(model, clip: clipID) }
    let property: KeyframedProperty
    let range: EditorCore.TimeRange
    let graph: KeyframeGraph
    let speed: Bool
    let limits: ClosedRange<Double>?
    @Binding var selection: EditorCore.Time?
    @Binding var seekTime: EditorCore.Time?
    let follow: (Time) -> Void

    private struct Grab {
        let session: KeyframeDragSession
        let axes: GraphAxes
        let hit: GraphHit
        var time: Time
        var value: Double
        var refused = false
        var lastDelta: CGSize?
    }

    @State private var grab: Grab?
    @State private var interrupted = false
    @GestureState private var dragging = false
    private let gold = Color(red: 1, green: 0.82, blue: 0.37)

    var body: some View {
        GeometryReader { area in
            let axes = grab?.axes ?? GraphAxes(size: area.size, range: range, bounds: speed ? graph.speedBounds :
                KeyframeGraphWindow.bounds(graph, range: range, selection: selection, property: property, limits: limits))
            let targets = axes.targets(graph, clip: clip, speed: speed, selection: selection, dragging: grab != nil)
            Canvas { context, _ in
                draw(&context, axes: axes, targets: targets)
            }
            .background(Color(red: 0.07, green: 0.086, blue: 0.118))
            .overlay { GraphPlayhead(clock: model.player.clock, axes: axes) }
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                guard canEdit else { return }
                let hit = GraphHit.nearest(location, in: targets)
                selection = hit?.key.time
                model.player.pause()
                let destination = hit?.key.time
                    ?? KeyframeGraphWindow.frame(at: axes.time(location.x), in: range, rate: model.project.settings.frameRate)
                seekTime = destination
                model.editorSeek(destination)
            }
            .gesture(DragGesture(minimumDistance: 5)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { event in
                    guard !interrupted, !speed else { return }
                    if grab == nil {
                        guard let hit = GraphHit.nearest(event.startLocation, in: targets),
                              let session = KeyframeDragSession(model, clip: clipID, property: property) else {
                            interrupted = true
                            return
                        }
                        selection = hit.key.time
                        grab = Grab(session: session, axes: axes, hit: hit, time: hit.key.time, value: hit.key.value)
                    }
                    move(event.translation)
                }
                .onEnded { event in
                    move(event.translation)
                    finish(cancel: false)
                    interrupted = false
                })
            .onChange(of: area.size) { _, _ in finish(cancel: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("keyframe.graph.plot")
            .accessibilityLabel(speed ? "Speed graph" : "Value graph")
            .accessibilityValue(selectionLabel(targets))
            .accessibilityAdjustableAction { direction in
                guard canEdit else { return }
                let sign = direction == .increment ? 1.0 : -1.0
                if speed || graph.showsPathDistance || selection == nil {
                    let rate = model.project.settings.frameRate
                    let step = rate.frame.scaled(by: sign)
                    model.player.pause()
                    let target = (selection ?? seekTime ?? model.player.time) + step
                    let destination = KeyframeGraphWindow.frame(at: target, in: range, rate: rate)
                    selection = nil
                    seekTime = destination
                    model.editorSeek(destination)
                } else {
                    nudge(value: sign * axes.span / 100)
                }
            }
            .accessibilityActions {
                if !speed, !clip.freeze, let selection {
                    let frame = model.project.settings.frameRate.frame
                    if selection - frame >= range.start {
                        Button("One frame earlier") { nudge(offset: -frame) }
                    }
                    if selection + frame <= range.end {
                        Button("One frame later") { nudge(offset: frame) }
                    }
                }
            }
        }
        .onChange(of: dragging) { _, active in
            if !active {
                finish(cancel: true)
                interrupted = false
            }
        }
        .onChange(of: ObjectIdentifier(model)) { _, _ in finish(cancel: true) }
        .onChange(of: model.selection) { _, _ in finish(cancel: true) }
        .onChange(of: speed) { _, _ in finish(cancel: true) }
        .onChange(of: range) { _, _ in finish(cancel: true) }
        .onChange(of: property) { _, _ in finish(cancel: true) }
        .onChange(of: clipID) { _, _ in finish(cancel: true) }
        .onDisappear { finish(cancel: true) }
    }

    private func selectionLabel(_ targets: [GraphHit]) -> String {
        guard let hit = targets.first(where: { $0.key.time == selection }) else {
            guard let seekTime else { return "No keyframe selected" }
            return model.project.settings.frameRate.timecode(seekTime) + ", no keyframe selected"
        }
        return model.project.settings.frameRate.timecode(hit.key.time) + ", " + GraphAxes.format(hit.value)
    }

    private func position(_ time: Time) -> Time {
        KeyframeGraphWindow.position(time, clip: clip, rate: model.project.settings.frameRate)
    }

    private func nudge(offset: Time = .zero, value: Double = 0) {
        guard !speed, canEdit, let selection, !graph.showsPathDistance || value == 0 else { return }
        guard (range.start...range.end).contains(selection + offset) else { return }
        if let moved = model.moveKeyframes(property, of: clipID, at: [selection], by: offset, valueBy: value)?.first {
            let time = position(moved)
            follow(time)
            self.selection = time
            seekTime = time
            model.player.pause()
            model.editorSeek(time)
        }
    }

    private func move(_ delta: CGSize) {
        guard var g = grab, g.session.accepts(model, clip: clipID, property: property),
              g.lastDelta != delta else { return }
        g.lastDelta = delta
        let target = g.axes.time(g.hit.point.x + delta.width)
        let value = g.axes.value(g.hit.point.y + delta.height)
        if let side = g.hit.side {
            g.refused = !model.setKeyframeHandle(property, of: clipID, at: g.time, side: side, toTime: target, value: value)
        } else {
            // The finger stays relative to the original point. The edit applies to the last accepted key.
            let rate = model.project.settings.frameRate
            let step = KeyframeGraphWindow.offset(from: g.hit.key.time, to: target, in: range, rate: rate)
            let offset = clip.freeze ? .zero : rate.snap(g.hit.key.time + step - g.time)
            let bounded = limits.map { min(max(value, $0.lowerBound), $0.upperBound) } ?? value
            let change = graph.showsPathDistance ? 0 : bounded - g.value
            if offset == .zero, abs(change) < 1e-10 {
                if g.refused { g.refused = false; grab = g }
                return
            }
            if let moved = model.moveKeyframes(property, of: clipID, at: [g.time], by: offset, valueBy: change)?.first {
                g.refused = false
                g.time = position(moved)
                g.value = bounded
                if selection != g.time { selection = g.time }
            } else {
                g.refused = true
            }
        }
        grab = g
    }

    private func finish(cancel: Bool) {
        guard let g = grab else { return }
        grab = nil
        if cancel && dragging { interrupted = true }
        let action = g.hit.side == nil ? "Move keyframes" : "Keyframe handle"
        let valid = g.session.accepts(model, clip: clipID, property: property)
        if g.session.finish(model, clip: clipID, property: property, action: cancel ? nil : action) {
            follow(g.time)
            seekTime = g.time
            model.editorSeek(g.time)
        } else if valid && selection == g.time {
            selection = g.hit.key.time
        }
    }

    private func draw(_ context: inout GraphicsContext, axes: GraphAxes, targets: [GraphHit]) {
        let rect = axes.rect
        let tint = speed ? Color(red: 0.33, green: 0.86, blue: 0.75) : Color(red: 0.47, green: 0.75, blue: 1)
        let accent = grab?.refused == true ? Color.red : gold
        var grid = Path()
        for i in 0...4 {
            let x = rect.minX + rect.width * CGFloat(i) / 4
            let y = rect.minY + rect.height * CGFloat(i) / 4
            grid.move(to: CGPoint(x: x, y: rect.minY))
            grid.addLine(to: CGPoint(x: x, y: rect.maxY))
            grid.move(to: CGPoint(x: rect.minX, y: y))
            grid.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.stroke(grid, with: .color(.white.opacity(0.10)))
        for (y, value) in [(rect.minY - 13, axes.high), (rect.maxY + 13, axes.low)] {
            let text = Text(axes.tick(value)).font(.caption2.monospacedDigit()).foregroundColor(.secondary)
            context.draw(text, at: CGPoint(x: 8, y: y), anchor: .leading)
        }
        if grab?.refused == true {
            let warning = Text("Move blocked").font(.caption2.bold()).foregroundColor(.red)
            context.draw(warning, at: CGPoint(x: rect.maxX, y: rect.minY - 13), anchor: .trailing)
        }
        var curve = Path()
        for (i, sample) in graph.samples.enumerated() {
            let point = axes.point(sample.time, speed ? sample.speed : sample.value)
            if i == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
        }
        context.stroke(curve, with: .color(tint), lineWidth: 2)
        if let selected = targets.first(where: { $0.key.time == selection }) {
            var line = Path()
            line.move(to: CGPoint(x: selected.point.x, y: rect.minY))
            line.addLine(to: CGPoint(x: selected.point.x, y: rect.maxY))
            context.stroke(line, with: .color(accent.opacity(0.7)), style: StrokeStyle(dash: [4, 3]))
            var arms = Path()
            for hit in targets where hit.side != nil {
                arms.move(to: selected.point)
                arms.addLine(to: hit.point)
            }
            context.stroke(arms, with: .color(accent), lineWidth: 1.5)
        }
        for hit in targets {
            let shape = hit.shape
            context.fill(shape, with: .color(hit.key.time == selection ? accent : tint))
            context.stroke(shape, with: .color(.black.opacity(0.8)), lineWidth: 1.5)
        }
    }
}

private struct GraphPlayhead: View {
    @ObservedObject var clock: PlayheadClock
    let axes: GraphAxes

    var body: some View {
        if clock.time >= axes.range.start && clock.time <= axes.range.end {
            Rectangle().fill(Color.cyan).frame(width: 2, height: 14)
                .position(x: axes.x(clock.time), y: 7)
                .allowsHitTesting(false)
        }
    }
}

private struct GraphHit {
    let key: KeyframeGraphKey
    let point: CGPoint
    let value: Double
    var side: KeyframeHandleSide?

    var shape: Path {
        let radius: CGFloat = side == nil ? 7 : 5
        let bounds = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        if side != nil || key.mode == .auto { return Path(ellipseIn: bounds) }
        if key.interpolation == .hold { return Path(bounds) }
        var diamond = Path()
        diamond.move(to: CGPoint(x: bounds.midX, y: bounds.minY))
        diamond.addLine(to: CGPoint(x: bounds.maxX, y: bounds.midY))
        diamond.addLine(to: CGPoint(x: bounds.midX, y: bounds.maxY))
        diamond.addLine(to: CGPoint(x: bounds.minX, y: bounds.midY))
        diamond.closeSubpath()
        return diamond
    }

    static func nearest(_ p: CGPoint, in targets: [Self]) -> Self? {
        targets.filter { abs($0.point.x - p.x) <= 22 && abs($0.point.y - p.y) <= 22 }.min {
            hypot($0.point.x - p.x, $0.point.y - p.y) < hypot($1.point.x - p.x, $1.point.y - p.y)
        }
    }
}

private extension GraphAxes {
    func targets(_ graph: KeyframeGraph, clip: Clip, speed: Bool, selection: Time?, dragging: Bool) -> [GraphHit] {
        let speeds = speed ? Dictionary(uniqueKeysWithValues: graph.samples.map { ($0.time, $0.speed) }) : [:]
        var hits: [GraphHit] = []
        for key in graph.keyframes where (range.start...range.end).contains(key.time) || (dragging && key.time == selection) {
            let value = speed ? speeds[key.time] ?? speeds[clip.timelineTime(atSource: key.sourceTime)] ?? 0 : key.value
            hits.append(GraphHit(key: key, point: point(key.time, value), value: value))
        }
        if !speed, let key = hits.first(where: { $0.key.time == selection })?.key {
            if let h = key.inHandle, (range.start...range.end).contains(h.time) {
                hits.append(GraphHit(key: key, point: point(h.time, h.value), value: h.value, side: .incoming))
            }
            if let h = key.outHandle, (range.start...range.end).contains(h.time) {
                hits.append(GraphHit(key: key, point: point(h.time, h.value), value: h.value, side: .outgoing))
            }
        }
        return hits
    }
}
