import Combine
import EditorCore
import SwiftUI

struct EditorTransport: View {
    @ObservedObject var model: EditorModel
    let player: PlayerEngine
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var playing = false
    @State private var locator: TimelineLocator.Request?
    @State private var markers = MarkerBounds([], at: .zero)

    var body: some View {
        let points = model.project.markers
        GeometryReader { area in
            let layout = TransportLayout(width: area.size.width, markers: !points.isEmpty,
                                         multicam: model.project.nested.contains { $0.multicam != nil })
            let device = UIDevice.current.userInterfaceIdiom
            let expanded = layout.navigation != .compact && typeSize <= .large && device == .pad
            let phoneClock = device == .phone && typeSize <= .large ? layout.phoneStepClockWidth : nil
            let fittedClock = typeSize <= .large ? layout.compactClockWidth : nil
            TransportButtons(model: model, playing: playing, markers: markers, layout: layout, expanded: expanded,
                             phoneSteps: phoneClock != nil,
                             compact: PanelLayout.scrollsTransport(width: area.size.width) || typeSize.isAccessibilitySize) {
                clockAndRange(expanded: expanded, inline: expanded && layout.fitsInlineClock, phoneClock: phoneClock ?? fittedClock)
            }
            .frame(height: area.size.height)
            .background {
                if expanded {
                    WorkspaceStrip()
                        .overlay(alignment: .top) { WorkspaceStrip.edge.frame(height: 1) }
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .popover(item: $locator) { request in
            TimelineLocator(model: model, request: request)
                .frame(idealWidth: 348, idealHeight: 270)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(270), .large])
                .presentationBackground(Studio.panel)
                .preferredColorScheme(.dark)
        }
        .onReceive(player.$isPlaying.removeDuplicates()) { value in
            if playing != value { playing = value }
        }
        .onReceive(player.clock.$time.map { MarkerBounds(points, at: $0) }.removeDuplicates()) { bounds in
            if markers != bounds { markers = bounds }
        }
    }

    private func clockAndRange(expanded: Bool, inline: Bool, phoneClock: CGFloat?) -> some View {
        let rate = model.project.settings.frameRate
        let layout = inline ? AnyLayout(HStackLayout(spacing: 0))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
        return HStack(spacing: 0) {
            layout {
                TransportTimecode(rate: rate, clock: player.clock, inline: inline, width: phoneClock,
                                  locate: locate, step: model.stepDisplayedFrame)
                if inline {
                    Text("/")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Studio.muted)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                }
                if expanded {
                    let duration = rate.timecode(model.project.duration)
                    Text(duration)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(red: 0.565, green: 0.608, blue: 0.675))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(width: inline ? 74 : 92, alignment: .leading)
                        .accessibilityLabel("Sequence duration")
                        .accessibilityValue(duration)
                }
            }
            .frame(width: expanded ? (inline ? 200 : 92) : nil, alignment: .leading)
            .overlay(alignment: .bottom) {
                if let range = model.markedRange, model.project.duration > .zero {
                    let duration = model.project.duration.seconds
                    let left = min(1, max(0, range.start.seconds / duration))
                    let right = min(1, max(left, range.end.seconds / duration))
                    GeometryReader { area in
                        Capsule().fill(Studio.gold)
                            .frame(width: max(2, area.size.width * CGFloat(right - left)))
                            .offset(x: min(area.size.width - 2, area.size.width * CGFloat(left)))
                    }
                    .frame(height: 2)
                    .background(Studio.line)
                    .offset(y: 5)
                    .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .overlay {
                // Keep the static clock readable separately from the duration.
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(perform: locate)
                    .accessibilityHidden(true)
            }
            .help("Go to Time")
            TransportRangeButton(model: model)
                .disabled(!model.isOpen || model.isDragging || model.project.isEmpty || model.isRecordingVoiceOver)
        }
    }

    private func locate() {
        guard model.keyboardReady, !model.project.isEmpty else { return }
        model.player.pause()
        let address = TimelineAddress(rate: model.project.settings.frameRate, duration: model.project.duration,
                                      origin: player.time)
        locator = TimelineLocator.Request(target: model.commandTarget, address: address)
    }
}

// A 24 fps project needs just 24 labels per second on a 120 Hz screen.
// Leave the timeline on the display clock for continuous scrolling.
private struct TransportTimecode: View {
    let rate: FrameRate
    let clock: PlayheadClock
    let inline: Bool
    let width: CGFloat?
    let locate: () -> Void
    let step: (Bool) -> Void
    @State private var displayedFrame: Int64?

    var body: some View {
        let frame = displayedFrame ?? rate.frameIndex(at: clock.time)
        let label = rate.timecode(rate.time(ofFrame: frame))
        Text(label)
            .font(inline ? .system(size: 16, weight: .medium, design: .monospaced)
                          : .system(.footnote, design: .monospaced).weight(.medium))
            .foregroundStyle(Studio.sky)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .frame(minWidth: inline ? 108 : (width ?? 76), maxWidth: inline ? 108 : width)
            .accessibilityLabel("Playhead time")
            .accessibilityValue(label)
            .accessibilityIdentifier("editor.timecode")
            .accessibilityHint("Double tap to go to a time or frame.")
            .accessibilityAction { locate() }
            .accessibilityAction(named: "Step back one frame") { step(false) }
            .accessibilityAction(named: "Step forward one frame") { step(true) }
            .onReceive(clock.$time.map { rate.frameIndex(at: $0) }.removeDuplicates()) { index in
                if displayedFrame != index { displayedFrame = index }
            }
    }
}

private extension EditorModel {
    func stepDisplayedFrame(forward: Bool) {
        guard keyboardReady, !project.isEmpty else { return }
        stepFrame(forward ? 1 : -1)
    }
}

// Markers are sorted. Only the endpoints determine whether a jump is available.
// The model still finds the nearest marker at the moment of the tap.
private struct MarkerBounds: Equatable {
    let earlier: Time?
    let later: Time?

    init(_ markers: [Marker], at time: Time) {
        earlier = markers.first.flatMap { $0.time < time ? $0.time : nil }
        later = markers.last.flatMap { $0.time > time ? $0.time : nil }
    }
}

// Observe edits for undo, redo and project status, without subscribing to each playhead tick.
private struct TransportButtons<Clock: View>: View {
    @ObservedObject var model: EditorModel
    let playing: Bool
    let markers: MarkerBounds
    private var player: PlayerEngine { model.player }

    let layout: TransportLayout
    let expanded: Bool
    let phoneSteps: Bool
    let compact: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let clock: () -> Clock

    var body: some View {
        Group {
            if expanded {
                navigation
            } else if phoneSteps {
                row.padding(.leading, 4)
            } else if compact {
                scrolling
            } else {
                ViewThatFits(in: .horizontal) {
                    row.padding(.horizontal, 8)
                    scrolling
                }
            }
        }
        .disabled(model.isDragging)
    }

    private var row: some View {
        HStack(spacing: 0) {
            clock()
            Spacer(minLength: 0)
            start
            if layout.markers { jump(forward: false) }
            if phoneSteps { step(forward: false) }
            play
            if phoneSteps { step(forward: true) }
            if layout.markers { jump(forward: true) }
            Spacer(minLength: 0)
            if layout.multicam { MulticamSwitch(model: model) }
            undo
            redo
        }
    }

    private var navigation: some View {
        let mode = layout.navigation
        return HStack(spacing: 0) {
            clock()
            if layout.multicam { MulticamSwitch(model: model) }
            Spacer(minLength: 0)
            if layout.markers {
                jump(forward: false)
                jump(forward: true)
            }
            undo
            redo
        }
        .padding(.horizontal, layout.fitsInlineClock ? 14 : 8)
        .overlay {
            HStack(spacing: 0) {
                start
                if mode == .edits { edit(forward: false) }
                if mode.showsSteps { step(forward: false) }
                play
                if mode.showsSteps { step(forward: true) }
                if mode == .edits { edit(forward: true) }
                control("Go to end", "forward.end") {
                    player.pause()
                    model.editorSeek(model.project.duration)
                }
            }
            .disabled(!model.isOpen || model.project.isEmpty || model.isRecordingVoiceOver)
        }
        .foregroundStyle(Color(red: 0.816, green: 0.835, blue: 0.878))
        .font(.system(size: 13, weight: .medium))
    }

    private func edit(forward: Bool) -> some View {
        control(forward ? "Next edit" : "Previous edit", forward ? "chevron.right.to.line" : "chevron.left.to.line") {
            player.pause()
            model.jumpToEdit(forward ? .next : .previous)
        }
    }

    private func step(forward: Bool) -> some View {
        control(forward ? "Step forward one frame" : "Step back one frame", forward ? "chevron.right" : "chevron.left") {
            model.stepDisplayedFrame(forward: forward)
        }
        .disabled(!model.keyboardReady || model.project.isEmpty)
    }

    private var scrolling: some View {
        let clockFirst = layout.clockFirst(largeText: typeSize > .large)
        return HStack(spacing: 0) {
            if layout.pinPairs { start }
            play
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    if !layout.pinPairs { start }
                    if clockFirst { clock() }
                    if layout.markers {
                        jump(forward: false)
                        jump(forward: true)
                    }
                    if layout.multicam { MulticamSwitch(model: model) }
                    if !clockFirst { clock() }
                    if !layout.pinPairs { redo }
                }
                .frame(minHeight: 44)
            }
            // A large clock can exceed the strip. Start at its frame digits
            // and keep Marks visible whenever both history buttons fit.
            .defaultScrollAnchor(layout.pinPairs && typeSize > .large ? .trailing : .leading)
            .accessibilityIdentifier("editor.transportScroll")
            undo
            if layout.pinPairs { redo }
        }
    }

    private var start: some View {
        control("Go to start", expanded ? "backward.end" : "backward.end.fill") {
            player.pause()
            model.editorSeek(.zero)
        }
        .disabled(!model.isOpen || model.project.isEmpty)
    }

    private var play: some View {
        let glyph = playing ? "pause" : "play"
        return control(playing ? "Pause" : "Play", expanded ? glyph : glyph + ".fill") {
            if model.editorIsPlaying { player.pause() } else { model.editorPlay() }
        }
        .foregroundStyle(expanded ? Studio.canvas : Studio.sky)
        .background(expanded ? Color(red: 0.655, green: 0.843, blue: 1) : Studio.sky.opacity(0.10),
                    in: Circle().inset(by: expanded ? 6 : 3))
        .accessibilityIdentifier("editor.play")
        .disabled(!model.isOpen || model.project.isEmpty)
    }

    private var undo: some View {
        control("Undo", "arrow.uturn.backward", action: model.undo)
            .accessibilityIdentifier("editor.undo")
            .accessibilityValue(model.undoName ?? "")
            .disabled(!model.canUndo)
    }

    private var redo: some View {
        control("Redo", "arrow.uturn.forward", action: model.redo)
            .accessibilityIdentifier("editor.redo")
            .accessibilityValue(model.redoName ?? "")
            .disabled(!model.canRedo)
    }

    private func jump(forward: Bool) -> some View {
        let marker = forward ? markers.later : markers.earlier
        return control(forward ? "Next marker" : "Previous marker", forward ? "forward.end" : "backward.end") {
            player.pause()
            model.goToMarker(forward: forward)
        }
        .disabled(!model.isOpen || model.project.isEmpty || marker == nil)
        .foregroundStyle(Studio.gold)
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: expanded ? 13 : 15, weight: expanded ? .medium : .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(title)
    }
}
