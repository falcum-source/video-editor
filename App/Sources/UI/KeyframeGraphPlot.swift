import EditorCore
import SwiftUI

struct KeyframeGraphPlot: View {
    let model: EditorModel
    let clipID: UUID
    let property: KeyframedProperty
    let range: EditorCore.TimeRange
    let graph: KeyframeGraph
    let speed: Bool
    @Binding var selection: EditorCore.Time?
    @Binding var seekTime: EditorCore.Time?

    private struct Grab {
        let axes: GraphAxes
        let hit: GraphHit
        let limits: ClosedRange<Double>?
        var time: Time
        var value: Double
        var refused = false
    }

    @State private var grab: Grab?
    @GestureState private var dragging = false
    private let gold = Color(red: 1, green: 0.82, blue: 0.37)

    var body: some View {
        GeometryReader { area in
            let axes = grab?.axes ?? GraphAxes(size: area.size, range: range,
                                               bounds: speed ? graph.speedBounds : graph.valueBounds)
            let targets = axes.targets(graph, speed: speed, selection: selection)
            Canvas { context, _ in
                draw(&context, axes: axes, targets: targets)
            }
            .background(Color(red: 0.07, green: 0.086, blue: 0.118))
            .overlay { GraphPlayhead(clock: model.player.clock, axes: axes) }
            .clipShape(.rect(cornerRadius: 7))
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                guard !model.isDragging else { return }
                let hit = GraphHit.nearest(location, in: targets)
                selection = hit?.key.time
                model.player.pause()
                let time = hit?.key.time ?? axes.time(location.x)
                let destination = model.project.settings.frameRate.snap(time).clamped(range.start, range.end)
                seekTime = destination
                model.editorSeek(destination)
            }
            .gesture(DragGesture(minimumDistance: 5)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { event in
                    guard !speed else { return }
                    if grab == nil {
                        guard !model.isDragging, let hit = GraphHit.nearest(event.startLocation, in: targets) else { return }
                        model.player.pause()
                        model.beginDrag()
                        selection = hit.key.time
                        grab = Grab(axes: axes, hit: hit, limits: valueLimits, time: hit.key.time, value: hit.key.value)
                    }
                    move(event.translation)
                }
                .onEnded { _ in finish(cancel: false) })
            .onChange(of: area.size) { _, _ in finish(cancel: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("keyframe.graph.plot")
            .accessibilityLabel(speed ? "Speed graph" : "Value graph")
            .accessibilityValue(selectionLabel(targets))
            .accessibilityAdjustableAction { direction in
                let sign = direction == .increment ? 1.0 : -1.0
                if speed || graph.showsPathDistance {
                    let step = model.project.settings.frameRate.frame.scaled(by: sign)
                    model.player.pause()
                    let destination = (model.player.time + step).clamped(range.start, range.end)
                    selection = nil
                    seekTime = destination
                    model.editorSeek(destination)
                } else {
                    nudge(value: sign * axes.span / 100)
                }
            }
            .accessibilityAction(named: "One frame earlier") { nudge(offset: -model.project.settings.frameRate.frame) }
            .accessibilityAction(named: "One frame later") { nudge(offset: model.project.settings.frameRate.frame) }
        }
        .onChange(of: dragging) { _, active in if !active { finish(cancel: true) } }
        .onChange(of: speed) { _, _ in finish(cancel: true) }
        .onChange(of: range) { _, _ in finish(cancel: true) }
        .onChange(of: property) { _, _ in finish(cancel: true) }
        .onChange(of: clipID) { _, _ in finish(cancel: true) }
        .onDisappear { finish(cancel: true) }
    }

    private func selectionLabel(_ targets: [GraphHit]) -> String {
        guard let hit = targets.first(where: { $0.key.time == selection }) else { return "No keyframe selected" }
        return model.project.settings.frameRate.timecode(hit.key.time) + ", " + GraphAxes.format(hit.value)
    }

    private func nudge(offset: Time = .zero, value: Double = 0) {
        guard !speed, !model.isDragging, let selection, !graph.showsPathDistance || value == 0 else { return }
        if let moved = model.moveKeyframes(property, of: clipID, at: [selection], by: offset, valueBy: value)?.first {
            self.selection = moved
            model.editorSeek(moved)
        }
    }

    // Keep the accepted value at the property limit so reversing a drag responds immediately.
    // Handle endpoints are allowed beyond these limits.
    private var valueLimits: ClosedRange<Double>? {
        switch property {
        case .clip(let p): return p.range
        case .mask(_, let p): return p.range
        case .shape(_, let p): return p.range
        case .lutIntensity: return 0...1
        case .effect(let id, let p):
            return model.project.clip(clipID)?.effects.first { $0.id == id }?.kind.parameter(p)?.range
        case .audioEffect(let id, let p):
            return model.project.clip(clipID)?.audioEffects.first { $0.id == id }?.kind.parameter(p)?.range
        }
    }

    private func move(_ delta: CGSize) {
        guard var g = grab, model.isDragging else { return }
        let target = g.axes.time(g.hit.point.x + delta.width)
        let value = g.axes.value(g.hit.point.y + delta.height)
        if let side = g.hit.side {
            g.refused = !model.setKeyframeHandle(property, of: clipID, at: g.time, side: side, toTime: target, value: value)
        } else {
            // The finger stays relative to the original point. The edit applies to the last accepted key.
            let step = model.project.settings.frameRate.snap(target - g.hit.key.time)
            let offset = g.hit.key.time + step - g.time
            let bounded = g.limits.map { min(max(value, $0.lowerBound), $0.upperBound) } ?? value
            let change = graph.showsPathDistance ? 0 : bounded - g.value
            if let moved = model.moveKeyframes(property, of: clipID, at: [g.time], by: offset, valueBy: change)?.first {
                g.refused = false
                g.time = moved
                g.value = bounded
                selection = moved
            } else {
                g.refused = true
            }
        }
        grab = g
    }

    private func finish(cancel: Bool) {
        guard let g = grab else { return }
        grab = nil
        guard model.isDragging else { return }
        if cancel {
            model.cancelDrag()
            if selection == g.time { selection = g.hit.key.time }
        } else {
            model.endDrag(g.hit.side == nil ? "Move keyframes" : "Keyframe handle")
            model.editorSeek(g.time)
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
            let text = Text(GraphAxes.format(value)).font(.caption2.monospacedDigit()).foregroundColor(.secondary)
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

private struct GraphAxes {
    let range: EditorCore.TimeRange
    let rect: CGRect
    let low: Double
    let high: Double
    var span: Double { high - low }

    init(size: CGSize, range: EditorCore.TimeRange, bounds: ClosedRange<Double>) {
        self.range = range
        rect = CGRect(x: 24, y: 24, width: max(1, size.width - 48), height: max(1, size.height - 48))
        let margin = bounds.lowerBound == bounds.upperBound ? max(abs(bounds.lowerBound) * 0.25, 0.5) : 0
        low = bounds.lowerBound - margin
        high = bounds.upperBound + margin
    }

    static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.significantDigits(1...4)))
    }

    func x(_ time: Time) -> CGFloat {
        rect.minX + rect.width * CGFloat((time - range.start).flicks) / CGFloat(max(1, range.duration.flicks))
    }

    func point(_ time: Time, _ value: Double) -> CGPoint {
        CGPoint(x: x(time), y: rect.maxY - rect.height * CGFloat((value - low) / span))
    }

    func time(_ x: CGFloat) -> Time {
        range.start + range.duration.scaled(by: Double(min(max((x - rect.minX) / rect.width, 0), 1)))
    }

    func value(_ y: CGFloat) -> Double {
        low + span * Double((rect.maxY - min(max(y, 8), rect.maxY + 16)) / rect.height)
    }

    func targets(_ graph: KeyframeGraph, speed: Bool, selection: Time?) -> [GraphHit] {
        let speeds = speed ? Dictionary(uniqueKeysWithValues: graph.samples.map { ($0.time, $0.speed) }) : [:]
        var hits: [GraphHit] = []
        for key in graph.keyframes where key.time >= range.start && key.time <= range.end {
            let value = speed ? speeds[key.time] ?? 0 : key.value
            hits.append(GraphHit(key: key, point: point(key.time, value), value: value))
        }
        if !speed, let key = hits.first(where: { $0.key.time == selection })?.key {
            if let h = key.inHandle {
                hits.append(GraphHit(key: key, point: point(h.time, h.value), value: h.value, side: .incoming))
            }
            if let h = key.outHandle {
                hits.append(GraphHit(key: key, point: point(h.time, h.value), value: h.value, side: .outgoing))
            }
        }
        return hits
    }
}
