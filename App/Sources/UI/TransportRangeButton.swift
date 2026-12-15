import EditorCore
import SwiftUI

struct TransportRangeButton: View {
    @ObservedObject var model: EditorModel
    @State private var showing = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let marked = model.inPoint != nil || model.outPoint != nil
        Button { showing = true } label: {
            Image(systemName: "timeline.selection")
                .foregroundStyle(marked ? Studio.gold : Studio.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Marks and shuttle")
        .accessibilityValue(marked ? "Marked" : "No marks")
        .popover(isPresented: $showing) {
            TransportRangePanel(model: model, shortcuts: model.shortcuts)
                .frame(idealWidth: 350, idealHeight: 318)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(318), .large])
                .presentationBackground(Studio.panel)
                .preferredColorScheme(.dark)
        }
    }
}

private struct TransportRangePanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var shortcuts: ShortcutSettings
    @Environment(\.dismiss) private var dismiss
    private var rate: FrameRate { model.project.settings.frameRate }
    private var blocked: Bool {
        !model.isOpen || model.isDragging || model.isRecordingVoiceOver || model.project.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Marks").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                ShuttleReadout(player: model.player, rate: rate)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
            }
            ScrollView {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        key("playback.previousEdit", "backward.end.fill", pause: true)
                        key("playback.stepBackward", "backward.frame.fill")
                        key("playback.stepForward", "forward.frame.fill")
                        key("playback.nextEdit", "forward.end.fill", pause: true)
                    }
                    HStack(spacing: 4) {
                        key("playback.shuttleBackward", "backward.fill")
                        key("playback.stop", "stop.fill")
                        key("playback.shuttleForward", "forward.fill")
                    }
                    markRow(incoming: true, point: model.inPoint)
                    markRow(incoming: false, point: model.outPoint)
                    HStack(spacing: 4) {
                        command("marks.clip", title: "Mark clip")
                            .disabled(model.selection == nil)
                        command("marks.clear", title: "Clear both")
                            .disabled(model.inPoint == nil && model.outPoint == nil)
                    }
                    Text("Out includes the current frame. The time shown is the end boundary.")
                        .font(.caption2).foregroundStyle(Studio.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(blocked)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(.footnote.weight(.medium))
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .background(Studio.panel)
    }

    private func markRow(incoming: Bool, point: Time?) -> some View {
        let endpoint = incoming ? "In" : "Out"
        let jumpID = "marks.goTo" + endpoint
        let label = point.map { rate.timecode($0) } ?? "—"
        return HStack(spacing: 4) {
            command(incoming ? "marks.in" : "marks.out", title: "Mark " + endpoint)
            Button { run(jumpID, pause: true) } label: {
                Text(label)
                    .monospacedDigit()
                    .foregroundStyle(Studio.gold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .frame(minWidth: 98, maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .keyboardShortcut(binding(jumpID))
            .accessibilityLabel("Go to " + endpoint)
            .accessibilityValue(label)
            .disabled(point == nil)
            Button { run("marks.clear" + endpoint) } label: {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(Studio.muted)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .keyboardShortcut(binding("marks.clear" + endpoint))
            .accessibilityLabel("Clear " + endpoint)
            .disabled(point == nil)
        }
    }

    private func key(_ id: String, _ symbol: String, pause: Bool = false) -> some View {
        command(id, title: nil, symbol: symbol, pause: pause)
    }

    private func command(_ id: String, title: String?, symbol: String? = nil, pause: Bool = false) -> some View {
        Button { run(id, pause: pause) } label: {
            HStack(spacing: 5) {
                if let title { Text(title) }
                if let symbol { Image(systemName: symbol) }
                if let key = shortcuts.shortcut(for: id), shortcuts.actionID(for: key) == id {
                    Text(key.display).font(.caption2).lineLimit(1)
                        .foregroundStyle(Studio.muted)
                        .minimumScaleFactor(0.7)
                }
            }
            .foregroundStyle(Studio.sky)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .background(Studio.card, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .keyboardShortcut(binding(id))
        .accessibilityLabel(model.action(id)?.title ?? id)
    }

    // The editor's UIKit responder yields to a presented popover. Keep the
    // displayed bindings usable here, including custom mappings.
    private func binding(_ id: String) -> KeyboardShortcut? {
        guard let key = shortcuts.shortcut(for: id), shortcuts.actionID(for: key) == id,
              key.keyCommandInput.count == 1, let character = key.keyCommandInput.first else { return nil }
        var flags: EventModifiers = []
        if key.modifiers.contains(.command) { flags.insert(.command) }
        if key.modifiers.contains(.control) { flags.insert(.control) }
        if key.modifiers.contains(.option) { flags.insert(.option) }
        if key.modifiers.contains(.shift) { flags.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: flags)
    }

    private func run(_ id: String, pause: Bool = false) {
        guard !blocked else { return }
        if pause { model.player.pause() }
        model.perform(actionID: id)
    }
}

// Keep the rapidly changing readout separate from shortcut resolution and mark controls.
private struct ShuttleReadout: View {
    @ObservedObject var player: PlayerEngine
    let rate: FrameRate

    var body: some View {
        HStack(spacing: 8) {
            Text("\(Int(player.currentShuttleRate))×").foregroundStyle(Studio.mint)
            Text(rate.timecode(player.time)).accessibilityIdentifier("shuttle.time")
        }
        .font(.caption.monospacedDigit())
    }
}
