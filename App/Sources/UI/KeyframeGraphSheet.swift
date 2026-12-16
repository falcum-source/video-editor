import Accessibility
import EditorCore
import SwiftUI

struct KeyframeGraphSheet: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    let property: KeyframedProperty
    let name: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var lineHeight: CGFloat = 18
    @State private var cache = KeyframeGraphCache()
    @State private var speed = false
    @State private var selection: EditorCore.Time?
    @State private var feedback = ""
    @State private var seekTime: EditorCore.Time?
    @State private var window: EditorCore.TimeRange?

    private let sky = Color(red: 0.53, green: 0.78, blue: 1)

    private var canEdit: Bool { !model.isDragging && KeyframeDragSession.isFocused(model, clip: clipID) }

    var body: some View {
        GeometryReader { area in
            let layout = KeyframeSheetLayout(size: area.size, lineHeight: lineHeight, largeText: typeSize.isAccessibilitySize)
            if let clip = model.project.clip(clipID) {
                let range = window ?? clip.range
                if let graph = sampled(clip, range: range) {
                    editor(graph, clip: clip, range: range, layout: layout)
                } else {
                    unavailable("This setting is no longer available.", layout: layout)
                }
            } else {
                unavailable("This clip is no longer available.", layout: layout)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .onChange(of: model.selection) { _, _ in
            if !KeyframeDragSession.isFocused(model, clip: clipID) { dismiss() }
        }
        .onChange(of: model.project.clip(clipID)?.range) { _, _ in
            window = nil
            selection = nil
            seekTime = nil
        }
        .task(id: feedback) {
            guard !feedback.isEmpty else { return }
            AccessibilityNotification.Announcement(feedback).post()
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { feedback = "" }
        }
    }

    private func unavailable(_ message: String, layout: KeyframeSheetLayout) -> some View {
        VStack {
            header(layout) { EmptyView() }
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ layout: KeyframeSheetLayout, @ViewBuilder tools: () -> some View) -> some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                if lineHeight <= 21, layout.titleWidth >= 96 {
                    Text("Keyframe graph").font(.subheadline.bold()).minimumScaleFactor(0.75)
                }
                Text(name).font(.caption).foregroundStyle(sky)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Keyframe graph, \(name)")
            .accessibilityAddTraits(.isHeader)
            tools()
            HStack(spacing: 0) {
                mode(false, layout: layout)
                mode(true, layout: layout)
            }
            .background(.white.opacity(0.06))
            Button { dismiss() } label: { icon("xmark") }
                .accessibilityLabel("Close keyframe graph")
        }
        .frame(height: 44)
    }

    private func mode(_ showSpeed: Bool, layout: KeyframeSheetLayout) -> some View {
        let active = speed == showSpeed
        let title = showSpeed ? "Speed" : "Value"
        return Button { speed = showSpeed } label: {
            Group {
                if layout.iconModes {
                    Image(systemName: showSpeed ? "speedometer" : "chart.xyaxis.line")
                        .font(.system(size: 18))
                } else {
                    Text(title).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
                }
            }
            .foregroundStyle(active ? sky : .white)
            .frame(width: layout.modeWidth, height: 44)
            .background(sky.opacity(active ? 0.19 : 0))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(title)
        .accessibilityIdentifier(showSpeed ? "keyframe.graph.speed" : "keyframe.graph.value")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func editor(_ graph: KeyframeGraph, clip: Clip, range: EditorCore.TimeRange,
                        layout: KeyframeSheetLayout) -> some View {
        let keys = graph.keyframes
        let key = keys.first { $0.time == selection }
        let cursor = key?.time ?? seekTime ?? model.player.time
        let tools = graphTools(clip, range: range, cursor: cursor, keys: keys)
            .frame(width: layout.toolWidth, height: 44)
        let content = VStack(spacing: 4) {
            if !layout.combined { actionRow(layout) { tools } }
            KeyframeGraphPlot(model: model, clip: clip, property: property, range: range,
                              graph: graph, speed: speed, limits: model.keyframeValueLimits(property, of: clipID),
                              selection: $selection, seekTime: $seekTime) { moved in
                if let window { self.window = KeyframeGraphWindow.following(moved, in: window) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: layout.plotHeight)
            .background(.black.opacity(0.26))
            ScrollView(.horizontal) {
                readout(graph, key: key, clip: clip)
                    .frame(minWidth: layout.size.width, minHeight: layout.readoutHeight)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(height: layout.readoutHeight)
            actionRow(layout) { actions(keys, cursor: cursor, key: key, clip: clip) }
        }
        return VStack(spacing: 4) {
            header(layout) { if layout.combined { tools } }
            if layout.scrolls {
                ScrollView { content }
                    .accessibilityIdentifier("keyframe.graph.scroll")
            } else {
                content
            }
        }
        .onAppear {
            let time = model.player.time
            selection = keys.min { abs(($0.time - time).flicks) < abs(($1.time - time).flicks) }?.time
        }
    }

    @ViewBuilder private func actionRow(_ layout: KeyframeSheetLayout, @ViewBuilder content: () -> some View) -> some View {
        if layout.size.width < 220 {
            ScrollView(.horizontal) { content().frame(width: 220) }
                .frame(height: 44)
        } else {
            content()
        }
    }

    private func actions(_ keys: [KeyframeGraphKey], cursor: Time, key: KeyframeGraphKey?, clip: Clip) -> some View {
        HStack(spacing: 0) {
            arrow(keys.last { $0.time < cursor }, forward: false, clip: clip)
            arrow(keys.first { $0.time > cursor || (key == nil && $0.time == cursor) }, forward: true, clip: clip)
            interpolation(key)
            Button {
                guard canEdit, let key else { return }
                let copied = model.copyKeyframes(property, of: clipID, at: [key.time])
                feedback = copied ? "Copied. Tap the graph to choose where to paste." : "Couldn’t copy this keyframe."
            } label: {
                icon("doc.on.doc")
            }
            .accessibilityLabel("Copy keyframe")
            .disabled(key == nil)
            Button {
                guard canEdit else { return }
                if let time = model.pasteKeyframes(into: property, of: clipID, at: model.player.time)?.first {
                    let actual = clip.timelineTime(atSource: clip.sourceTime(at: time))
                    let position = KeyframeGraphWindow.position(actual, clip: clip,
                                                                 rate: model.project.settings.frameRate)
                    reveal(position, in: clip)
                    feedback = "Pasted at the playhead."
                } else {
                    feedback = "Couldn’t paste. Tap inside the clip and check the track lock."
                }
            } label: {
                icon("doc.on.clipboard")
            }
            .accessibilityLabel("Paste keyframe")
            .accessibilityHint("Replaces any keyframe at the playhead")
            .disabled(!model.canPasteKeyframes)
        }
        .frame(height: 44)
        .foregroundStyle(sky)
        .disabled(model.isDragging)
    }

    private func sampled(_ clip: Clip, range: TimeRange) -> KeyframeGraph? {
        cache.read(clip: clip, range: range, rate: model.project.settings.frameRate, property: property) {
            model.keyframeGraph(property, of: clipID, range: range)
        }
    }

    private func reveal(_ time: Time, in clip: Clip) {
        selection = time
        seekTime = time
        feedback = ""
        if let window, !(window.start...window.end).contains(time) {
            zoom(window.duration, around: time, in: clip)
        }
        model.player.pause()
        model.editorSeek(time)
    }

    private func zoom(_ duration: Time, around cursor: Time, in clip: Clip) {
        guard canEdit else { return }
        let next = KeyframeGraphWindow.focus(cursor, duration: duration, in: clip.range,
                                             rate: model.project.settings.frameRate)
        window = next == clip.range ? nil : next
        feedback = ""
    }

    // An unrelated undo could remove this sheet's clip or effect and strand Redo.
    private func graphEdit(_ name: String?) -> Bool {
        guard let name else { return false }
        return ["Move keyframes", "Keyframe handle", "Keyframe interpolation", "Paste keyframes"].contains(name)
    }

    private func history(redo: Bool, cursor: Time, keys: [KeyframeGraphKey]) {
        guard canEdit else { return }
        // Moving a key preserves its order. After an undo across a long
        // interval the nearest key by time can be its neighbour instead.
        let move = (redo ? model.redoName : model.undoName) == "Move keyframes"
        let index = move ? keys.firstIndex(where: { $0.time == cursor }) : nil
        if redo { model.redo() } else { model.undo() }
        guard let clip = model.project.clip(clipID) else { return }
        let times = sampled(clip, range: window ?? clip.range)?.keyframes.map(\.time) ?? []
        if let index, times.indices.contains(index) {
            reveal(times[index], in: clip)
        } else if let closest = times.min(by: { abs(($0 - cursor).flicks) < abs(($1 - cursor).flicks) }) {
            reveal(closest, in: clip)
        } else {
            selection = nil
            feedback = ""
        }
    }

    private func graphTools(_ clip: Clip, range: EditorCore.TimeRange, cursor: Time, keys: [KeyframeGraphKey]) -> some View {
        let rate = model.project.settings.frameRate
        let frames = max(1, rate.frameIndex(at: rate.ceil(range.duration)))
        let detail = rate.frame.scaled(by: 2)
        return HStack(spacing: 0) {
            Button { history(redo: false, cursor: cursor, keys: keys) } label: { icon("arrow.uturn.backward") }
                .disabled(!model.canUndo || !graphEdit(model.undoName))
                .accessibilityLabel("Undo " + (model.undoName ?? ""))
                .accessibilityIdentifier("keyframe.graph.undo")
            Button { history(redo: true, cursor: cursor, keys: keys) } label: { icon("arrow.uturn.forward") }
                .disabled(!model.canRedo || !graphEdit(model.redoName))
                .accessibilityLabel("Redo " + (model.redoName ?? ""))
                .accessibilityIdentifier("keyframe.graph.redo")
            Spacer(minLength: 0)
            Button { zoom(range.duration.scaled(by: 2), around: cursor, in: clip) } label: {
                icon("minus.magnifyingglass")
            }
            .accessibilityLabel("Zoom graph out")
            .disabled(window == nil)
            Menu {
                Button("Fit clip") { zoom(clip.duration, around: cursor, in: clip) }
                Button("One second") { zoom(Time(seconds: 1), around: cursor, in: clip) }
                Button("Frame detail") { zoom(detail, around: cursor, in: clip) }
            } label: {
                HStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        Text(window == nil ? "Fit" : "\(frames)f").lineLimit(1)
                        Image(systemName: "magnifyingglass").font(.system(size: 16))
                    }
                    Image(systemName: "chevron.down").font(.system(size: 10))
                }
                .font(.caption.monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Graph zoom")
            .accessibilityValue("\(frames) frames")
            .accessibilityIdentifier("keyframe.graph.zoom")
            Button { zoom(range.duration.scaled(by: 0.5), around: cursor, in: clip) } label: {
                icon("plus.magnifyingglass")
            }
            .accessibilityLabel("Zoom graph in")
            .disabled(range.duration <= detail)
        }
        .foregroundStyle(sky)
        .disabled(model.isDragging)
    }

    private func sampleAtSource(_ key: KeyframeGraphKey, graph: KeyframeGraph, clip: Clip) -> KeyframeGraphSample? {
        let raw = clip.timelineTime(atSource: key.sourceTime)
        return graph.samples.first { $0.time == raw }
    }

    private func readout(_ graph: KeyframeGraph, key: KeyframeGraphKey?, clip: Clip) -> some View {
        HStack(spacing: 8) {
            if !feedback.isEmpty {
                Text(feedback).foregroundStyle(sky)
            } else if let key {
                Text(model.project.settings.frameRate.timecode(key.time)).foregroundStyle(sky)
                if graph.showsPathDistance { Text("Along path") }
                Spacer(minLength: 0)
                if speed, let sample = graph.samples.first(where: { $0.time == key.time })
                    ?? sampleAtSource(key, graph: graph, clip: clip) {
                    Text("\(GraphAxes.format(sample.speed)) /s")
                } else {
                    Text(GraphAxes.format(key.value))
                }
            } else {
                Text("Select a keyframe to edit its curve.")
            }
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
    }

    private func arrow(_ key: KeyframeGraphKey?, forward: Bool, clip: Clip) -> some View {
        Button {
            guard canEdit, let key else { return }
            reveal(key.time, in: clip)
        } label: {
            icon(forward ? "chevron.right" : "chevron.left")
        }
        .accessibilityLabel(forward ? "Next keyframe" : "Previous keyframe")
        .disabled(key == nil)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17)).frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func interpolation(_ key: KeyframeGraphKey?) -> some View {
        let title = key?.interpolation?.title ?? (key == nil ? "Interpolation" : "Custom")
        return Menu {
            ForEach(KeyframeInterpolation.allCases, id: \.self) { style in
                Button {
                    guard canEdit, let key else { return }
                    let changed = model.setKeyframeInterpolation(style, property, of: clipID, at: [key.time])
                    feedback = changed ? "" : "Couldn’t change interpolation. Check the track lock."
                } label: {
                    if key?.interpolation == style {
                        Label(style.title, systemImage: "checkmark")
                    } else {
                        Text(style.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Text(title).lineLimit(1)
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.system(size: 16))
                }
                Image(systemName: "chevron.down").font(.system(size: 10))
            }
            .font(.caption.bold())
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .background(sky.opacity(0.12))
        }
        .accessibilityLabel("Interpolation")
        .accessibilityValue(title)
        .accessibilityIdentifier("keyframe.graph.interpolation")
        .disabled(key == nil)
    }
}
