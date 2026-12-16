import Combine
import EditorCore
import SwiftUI

struct EditorTransport: View {
    @ObservedObject var model: EditorModel
    let player: PlayerEngine
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var playing = false
    @State private var markers = MarkerBounds([], at: .zero)

    var body: some View {
        let points = model.project.markers
        GeometryReader { area in
            let layout = TransportLayout(width: area.size.width, markers: !points.isEmpty,
                                         multicam: model.project.nested.contains { $0.multicam != nil })
            TransportButtons(model: model, playing: playing, markers: markers, layout: layout,
                             compact: PanelLayout.scrollsTransport(width: area.size.width) || typeSize.isAccessibilitySize) {
                clockAndRange
            }
            .frame(height: area.size.height)
        }
        .buttonStyle(.plain)
        .onReceive(player.$isPlaying.removeDuplicates()) { value in
            if playing != value { playing = value }
        }
        .onReceive(player.clock.$time.map { MarkerBounds(points, at: $0) }.removeDuplicates()) { bounds in
            if markers != bounds { markers = bounds }
        }
    }

    private var clockAndRange: some View {
        HStack(spacing: 0) {
            TransportTimecode(rate: model.project.settings.frameRate, clock: player.clock)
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
            TransportRangeButton(model: model)
                .disabled(!model.isOpen || model.isDragging || model.project.isEmpty || model.isRecordingVoiceOver)
        }
    }
}

// A 24 fps project needs just 24 labels per second on a 120 Hz screen.
// Leave the timeline on the display clock for continuous scrolling.
private struct TransportTimecode: View {
    let rate: FrameRate
    let clock: PlayheadClock
    @State private var displayedFrame: Int64?

    var body: some View {
        let frame = displayedFrame ?? rate.frameIndex(at: clock.time)
        let label = rate.timecode(rate.time(ofFrame: frame))
        Text(label)
            .font(.system(.footnote, design: .monospaced).weight(.medium))
            .foregroundStyle(Studio.sky)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .frame(minWidth: 76)
            .accessibilityLabel("Playhead time")
            .accessibilityValue(label)
            .accessibilityIdentifier("editor.timecode")
            .onReceive(clock.$time.map { rate.frameIndex(at: $0) }.removeDuplicates()) { index in
                if displayedFrame != index { displayedFrame = index }
            }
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
    let compact: Bool
    @ViewBuilder let clock: () -> Clock

    var body: some View {
        Group {
            if compact {
                scrolling
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        clock()
                        Spacer(minLength: 0)
                        start
                        if layout.markers { jump(forward: false) }
                        play
                        if layout.markers { jump(forward: true) }
                        Spacer(minLength: 0)
                        if layout.multicam { MulticamSwitch(model: model) }
                        undo
                        redo
                    }
                    .padding(.horizontal, 8)
                    scrolling
                }
            }
        }
        .disabled(model.isDragging)
    }

    private var scrolling: some View {
        HStack(spacing: 0) {
            if layout.pinPairs { start }
            play
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    if !layout.pinPairs { start }
                    if layout.markers {
                        jump(forward: false)
                        jump(forward: true)
                    }
                    if layout.multicam { MulticamSwitch(model: model) }
                    clock()
                    if !layout.pinPairs { redo }
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("editor.transportScroll")
            undo
            if layout.pinPairs { redo }
        }
    }

    private var start: some View {
        control("Go to start", "backward.end.fill") {
            player.pause()
            model.editorSeek(.zero)
        }
        .disabled(!model.isOpen || model.project.isEmpty)
    }

    private var play: some View {
        control(playing ? "Pause" : "Play", playing ? "pause.fill" : "play.fill") {
            if model.editorIsPlaying { player.pause() } else { model.editorPlay() }
        }
        .foregroundStyle(Studio.sky)
        .background(Studio.sky.opacity(0.10), in: Circle().inset(by: 3))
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
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}
