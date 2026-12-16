import Combine
import EditorCore
import SwiftUI

struct TrackMixerPanel: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var playing = false
    @State private var removing: Submix?

    var body: some View {
        let project = model.project
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ViewThatFits() {
                    Text("Audio mixer").fixedSize()
                    Text("Mixer").fixedSize()
                    Image(systemName: "slider.vertical.3").font(.system(size: 18))
                }
                .font(.headline)
                .accessibilityLabel("Audio mixer")
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { model.player.togglePlay() } label: {
                    headerIcon(playing ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(playing ? "Pause" : "Play")
                .accessibilityIdentifier("mixer.transport")
                .onReceive(model.player.$isPlaying.removeDuplicates()) { playing = $0 }
                Button { model.undo() } label: {
                    headerIcon("arrow.uturn.backward")
                }
                .accessibilityLabel("Undo")
                .accessibilityValue(model.undoName ?? "")
                .accessibilityIdentifier("mixer.undo")
                .disabled(!model.canUndo || model.isDragging)
                Button { model.addSubmix() } label: {
                    headerIcon("plus")
                }
                .accessibilityLabel("Add submix")
                .disabled(model.isDragging)
                Button { dismiss() } label: {
                    ViewThatFits() {
                        Text("Done").fixedSize()
                        Image(systemName: "checkmark").font(.system(size: 18, weight: .semibold))
                    }
                    .frame(width: 52, height: 48).contentShape(Rectangle())
                }
                .accessibilityLabel("Done")
            }
            .frame(height: 48)
            .padding(.horizontal, 12).padding(.top, 8)
            Divider()
            ScrollView {
                VStack(spacing: 8) {
                    MixerChannel(model: model, strip: .master, title: "Master", gain: project.masterVolume)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 294), spacing: 8, alignment: .top)], spacing: 8) {
                        ForEach(project.mix.submixes) { bus in
                            MixerChannel(model: model, strip: .submix(bus.id), title: bus.name, gain: bus.volume,
                                         pan: bus.pan, muted: bus.muted, solo: bus.solo, output: bus.output,
                                         remove: { removing = bus })
                        }
                        ForEach(project.audioTracks + project.videoTracks) { track in
                            MixerChannel(model: model, strip: .track(track.id), title: track.name, gain: track.volume,
                                         pan: track.pan, muted: track.muted, solo: track.solo,
                                         output: project.trackMix(track.id).output)
                        }
                    }
                }
                .padding(10)
            }
            .accessibilityIdentifier("mixer.strips")
        }
        .background(Studio.canvas)
        .tint(Studio.sky)
        .preferredColorScheme(.dark)
        .confirmationDialog("Remove \(removing?.name ?? "submix") and its sends?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { bus in
            Button("Remove submix", role: .destructive) { model.removeSubmix(bus.id) }
        }
    }

    private func headerIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17))
            .frame(width: 48, height: 48).contentShape(Rectangle())
    }
}

struct MixerChannel: View {
    @ObservedObject var model: EditorModel
    let strip: MixStrip
    let title: String
    let gain: Double
    var pan = 0.0
    var muted = false
    var solo = false
    var output: UUID?
    var remove: (() -> Void)?
    var embedded = false
    @State private var showDetails = false
    @State private var name = ""
    @State private var renaming = false

    private var accent: Color {
        switch strip {
        case .master: return Studio.mint
        case .submix: return Studio.lilac
        case .track: return Studio.sky
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if embedded {
                    HStack(spacing: 4) { channelActions }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { channelName; Spacer(minLength: 0); channelActions }
                        VStack(alignment: .leading, spacing: 0) {
                            channelName
                            HStack(spacing: 4) { channelActions }
                        }
                    }
                }
            }
            .disabled(model.isDragging)
            StereoMeter(meters: model.audioMeters, strip: strip)
            MixerFader(model: model, channel: title, strip: strip, parameter: .volume, base: gain) {
                volume("Volume", gain) { value in
                    switch strip {
                    case .master: model.setMasterVolume(value)
                    case .track(let id): model.setTrackVolume(id, value)
                    case .submix(let id): model.setSubmixVolume(id, value)
                    }
                }
            }
            if strip != .master {
                MixerFader(model: model, channel: title, strip: strip, parameter: .pan, base: pan) {
                    let position = abs(pan) < 0.005 ? "Centre" : "\(pan < 0 ? "L" : "R") \(Int((abs(pan) * 100).rounded()))"
                    MixerSlider(model: model, name: "Pan", channel: title, value: pan, range: Mixer.panRange,
                                readout: position, reset: 0, stacked: embedded) { value in
                        switch strip {
                        case .track(let id): model.setTrackPan(id, value)
                        case .submix(let id): model.setSubmixPan(id, value)
                        case .master: break
                        }
                    }
                }
            }
            if embedded {
                Button { showDetails.toggle() } label: {
                    Label("Effects", systemImage: showDetails ? "chevron.up" : "chevron.down")
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(title) effects")
                .accessibilityValue(showDetails ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("mixer.details.\(title)")
                .disabled(model.isDragging)
            }
            if showDetails {
                Divider()
                MixerInserts(model: model, strip: strip, channel: title, accent: accent)
                if !embedded, case .track(let id) = strip { sends(id) }
                if !embedded, case .submix(let id) = strip {
                    HStack {
                        Button("Rename") { name = title; renaming = true }.frame(minHeight: 44)
                        Spacer()
                        Button("Remove", role: .destructive) { remove?() }.frame(minHeight: 44)
                    }
                    .alert("Rename submix", isPresented: $renaming) {
                        TextField("Name", text: $name)
                        Button("Save") { model.renameSubmix(id, to: name) }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel", role: .cancel) {}
                    }
                }
            }
        }
        .font(.caption)
        .tint(accent)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Studio.panel)
    }

    private var channelName: some View {
        Text(title).font(.subheadline.bold()).foregroundStyle(accent)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var channelActions: some View {
        if strip != .master {
            toggle("M", "Mute", muted, .red) {
                switch strip {
                case .track(let id): model.setTrackMuted(id, !muted)
                case .submix(let id): model.setSubmixMuted(id, !muted)
                case .master: break
                }
            }
            toggle("S", "Solo", solo, Studio.gold) {
                switch strip {
                case .track(let id): model.setTrackSolo(id, !solo)
                case .submix(let id): model.setSubmixSolo(id, !solo)
                case .master: break
                }
            }
            if embedded { route.labelStyle(.iconOnly) } else { route }
        }
        if !embedded {
            Button { showDetails.toggle() } label: {
                Image(systemName: showDetails ? "chevron.up" : "slider.horizontal.3")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("\(title) effects and sends")
            .accessibilityValue(showDetails ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("mixer.details.\(title)")
        }
    }

    private func toggle(_ symbol: String, _ label: String, _ on: Bool, _ color: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol).bold().foregroundStyle(on ? Color.black : Color.primary)
                .frame(width: 44, height: 34)
                .background(on ? color : Studio.card)
                .frame(height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(label) \(title)")
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityIdentifier("mixer.\(label)")
    }

    private var route: some View {
        let project = model.project
        let destination = output.flatMap { project.submix($0)?.name } ?? "Master"
        return Menu {
            Picker("Output", selection: Binding(get: { output }, set: { newOutput in
                switch strip {
                case .track(let id): model.setTrackOutput(id, to: newOutput)
                case .submix(let id): model.setSubmixOutput(id, to: newOutput)
                case .master: break
                }
            })) {
                Text("Master").tag(nil as UUID?)
                ForEach(project.mix.submixes) { bus in
                    if !project.submixChain(from: bus.id).contains(where: { MixStrip.submix($0.id) == strip }) {
                        Text(bus.name).tag(Optional(bus.id))
                    }
                }
            }
        } label: {
            Label(destination, systemImage: "arrow.turn.down.right")
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, maxWidth: 94, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("\(title) output")
        .accessibilityValue(destination)
    }

    private func volume(_ label: String, _ value: Double, change: @escaping (Double) -> Void) -> some View {
        let db = Mixer.decibels(value)
        let text = value == 0 ? "−∞ dB" : String(format: "%.1f dB", db)
        return MixerSlider(model: model, name: label, channel: title, value: max(-60, db),
                           range: -60...Mixer.decibels(Mixer.volumeRange.upperBound), readout: text, reset: 0, stacked: embedded) {
            change($0 <= -60 ? 0 : Mixer.gain(decibels: $0))
        }
    }

    @ViewBuilder private func sends(_ id: UUID) -> some View {
        let project = model.project
        let sends = project.trackMix(id).sends
        Menu {
            ForEach(project.mix.submixes) { bus in
                Button(bus.name) { model.addSend(from: id, to: bus.id) }
                    .disabled(sends.contains { $0.submix == bus.id })
            }
        } label: {
            Label("Add send", systemImage: "plus").frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(project.mix.submixes.isEmpty)
        ForEach(sends) { send in
            let bus = project.submix(send.submix)?.name ?? "Submix"
            HStack {
                Text(bus)
                Spacer()
                Button(send.preFader ? "Pre-fader" : "Post-fader") {
                    model.setSendPreFader(send.id, of: id, !send.preFader)
                }.frame(minHeight: 44)
                Button(role: .destructive) { model.removeSend(send.id, from: id) } label: {
                    Image(systemName: "minus.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("Remove send to \(bus)")
            }
            volume("Send", send.level) { model.setSendLevel(send.id, of: id, $0) }
        }
    }
}

struct MixerSlider: View {
    let model: EditorModel
    let name: String
    let channel: String
    let value: Double
    let range: ClosedRange<Double>
    let readout: String
    let reset: Double
    var stacked = false
    @Environment(\.dynamicTypeSize) private var typeSize
    let change: (Double) -> Void

    var body: some View {
        let slider = InspectorSlider(model: model, label: "\(channel) \(name)", reading: readout,
                                     value: Binding(get: { value }, set: change), limits: range,
                                     action: "Mix \(channel) \(name)", identifier: "mixer.\(name)", pauseOnBegin: false)
        let resetButton = Button { if !model.isDragging { change(reset) } } label: {
            Text(readout).monospacedDigit().frame(minWidth: 68, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Reset \(channel) \(name)")
        .accessibilityValue(readout)
        .disabled(model.isDragging)
        if stacked || typeSize > .large {
            VStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) { Text(name); Spacer(minLength: 0); resetButton }
                    VStack(alignment: .leading, spacing: 0) { Text(name); resetButton }
                }
                slider
            }
        } else {
            MixerSliderLayout {
                Text(name).frame(maxWidth: .infinity, alignment: .leading)
                slider
                resetButton.lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// Reposition the same UISlider when the sheet crosses a grid breakpoint.
// Creating a second candidate slider could interrupt a live undo group.
private struct MixerSliderLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? 256
        let width = proposed.isFinite ? max(68, proposed) : 256
        return CGSize(width: width, height: MixerSliderFrames(width: width).slider.maxY)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = MixerSliderFrames(width: bounds.width)
        for (item, rect) in zip(subviews, [frames.title, frames.slider, frames.reset]) {
            item.place(at: CGPoint(x: bounds.minX + rect.midX, y: bounds.minY + rect.midY),
                       anchor: .center, proposal: ProposedViewSize(rect.size))
        }
    }
}

// Only this view subscribes to the 20 Hz readings. Each channel shows RMS with a peak tick.
private struct StereoMeter: View {
    @ObservedObject var meters: AudioMeters
    let strip: MixStrip

    var body: some View {
        let levels = meters.level(of: strip)
        let peak = levels.channels.map(\.peak).max() ?? AudioLevels.floor
        let display = peak <= AudioLevels.floor ? "−∞" : String(format: "%.1f", peak)
        HStack {
            VStack(spacing: 2) {
                ForEach(levels.channels.indices, id: \.self) { index in
                    let level = levels.channels[index]
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Studio.header)
                            Rectangle().fill(Studio.mint).frame(width: width(level.rms, geo.size.width))
                            Rectangle().fill(level.clipped ? Color.red : Studio.gold).frame(width: 2)
                                .offset(x: width(level.peak, max(0, geo.size.width - 2)))
                                .opacity(level.peak > -60 ? 1 : 0)
                        }
                    }.frame(height: 5)
                }
            }
            Text("−60.0").monospacedDigit().fixedSize().hidden()
                .frame(minWidth: 46)
                .overlay(alignment: .trailing) {
                    Text(display).monospacedDigit().foregroundStyle(peak >= 0 ? Color.red : Studio.muted)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stereo peak")
        .accessibilityValue("\(display) dBFS")
    }

    private func width(_ db: Double, _ full: CGFloat) -> CGFloat {
        full * CGFloat(min(1, max(0, (db + 60) / 60)))
    }
}
