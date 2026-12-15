import EditorCore
import SwiftUI

struct PictureLayoutPanel: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @ObservedObject var analysis: AnalysisProgress
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable {
        case inset = "Picture in picture"
        case split = "Split screen"
        case camera = "Facecam"
        case stacked = "Facecam above game"
        case reset = "Reset selected clip"
    }

    @State private var mode = Mode.inset
    @State private var corner = LayoutCorner.bottomRight
    @State private var shape = LayoutShape.rounded
    @State private var size = 0.33
    @State private var share = 0.40
    @State private var gap = 0.01
    @State private var fill = true
    @State private var slide = false
    @State private var layout: SplitLayout?
    @State private var face: PictureBox?
    @State private var search: Task<Void, Never>?
    @State private var failure: String?

    private var split: SplitLayout { layout ?? .twoUp(for: model.project.settings) }
    private var clips: [UUID] { Array(model.layoutCandidates.prefix(split.cellCount)) }
    private var canFind: Bool { model.project.mediaItem(clip.mediaID)?.kind == .video }
    private var options: LayoutOptions {
        var result = LayoutOptions(gap: gap, fill: fill)
        if mode == .camera || mode == .inset {
            result = .pictureInPicture
            if mode == .camera && shape == .rectangle { result.roundness = 0 }
        }
        if slide { result.slideIn = Time(seconds: 0.3) }
        return result
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Button("Cancel") { dismiss() }.frame(minHeight: 44)
                Spacer()
                Text("Picture layouts").font(.subheadline.bold())
                Spacer()
                Button("Apply", action: apply)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("layout.apply")
                    .disabled(search != nil || (mode == .stacked && face == nil) ||
                              (mode == .split && clips.count != split.cellCount))
            }
            Divider()
            ScrollView {
                VStack(spacing: 2) {
                    Picker("Layout", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { choice in
                            if choice != .stacked || canFind {
                                Text(choice.rawValue).tag(choice)
                            }
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .disabled(search != nil)
                    .accessibilityIdentifier("layout.mode")
                    if mode != .reset {
                        preview
                        if mode == .split { splitSettings }
                        if mode == .camera || mode == .stacked { faceSettings }
                        if mode == .camera || mode == .inset { insetSettings }
                        if mode == .stacked {
                            Text("Adds a silent copy above the game.").foregroundStyle(Studio.muted)
                            slider("Face height", $share, 0.15...0.85)
                        }
                        if mode == .split || mode == .stacked {
                            slider("Gap", $gap, 0...0.1)
                            Toggle("Crop to fill", isOn: $fill).frame(minHeight: 44)
                        }
                        Toggle("Slide in", isOn: $slide).frame(minHeight: 44)
                    }
                    Text("Replaces position, scale and rotation keyframes and simple crops. Undo restores them.")
                        .font(.caption).foregroundStyle(Studio.muted)
                    if let failure { Text(failure).foregroundStyle(Studio.gold) }
                }
            }
        }
        .onChange(of: mode) { _, _ in failure = nil }
        .onDisappear(perform: cancelSearch)
        .font(.footnote)
        .tint(Studio.sky)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Studio.panel)
        .preferredColorScheme(.dark)
    }

    private var splitSettings: some View {
        VStack(spacing: 3) {
            Picker("Arrangement", selection: Binding(get: { split }, set: { layout = $0 })) {
                ForEach(SplitLayout.allCases, id: \.self) { choice in
                    Label(choice.title, systemImage: choice.symbol).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            if clips.count < split.cellCount {
                Text("Stack \(split.cellCount) visible clips at the playhead. Found \(clips.count).")
                    .foregroundStyle(Studio.gold)
            } else {
                Text("From the top track down").foregroundStyle(Studio.muted)
                ForEach(Array(clips.enumerated()), id: \.element) { index, id in
                    if let source = model.project.clip(id), let item = model.project.mediaItem(source.mediaID) {
                        Text("\(index + 1) · \(item.name)").lineLimit(1)
                    }
                }
            }
        }
    }

    private var insetSettings: some View {
        VStack(spacing: 0) {
            Picker("Corner", selection: $corner) {
                ForEach(LayoutCorner.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            if mode == .camera {
                Picker("Shape", selection: $shape) {
                    ForEach(LayoutShape.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
            }
            slider("Width", $size, 0.05...1)
        }
    }

    @ViewBuilder private var faceSettings: some View {
        if search != nil {
            HStack {
                ProgressView(value: analysis.fraction)
                Button("Stop", action: cancelSearch).frame(minWidth: 44, minHeight: 44)
            }
        } else if face != nil {
            Button("Clear face crop") { face = nil }.frame(minHeight: 44)
        } else if canFind {
            Button("Find face near playhead") {
                failure = nil
                search = Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    let box = await model.suggestFaceBox(in: clip.id)
                    guard !Task.isCancelled else { return }
                    search = nil
                    face = box
                    if box == nil { failure = model.message }
                }
            }
            .frame(minHeight: 44)
            .disabled(analysis.isRunning)
        }
    }

    private func cancelSearch() {
        guard let search else { return }
        search.cancel()
        if analysis.kind == .faces && analysis.clipID == clip.id { model.cancelAnalysis() }
        self.search = nil
    }

    private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label)
            Slider(value: value, in: range, step: 0.01)
                .frame(minHeight: 44)
                .accessibilityLabel(label)
            Text(value.wrappedValue.formatted(.percent)).monospacedDigit()
        }
    }

    private var cells: [LayoutCell] {
        switch mode {
        case .split: return model.layoutCells(split, options: options)
        case .stacked:
            let settings = model.project.settings
            let space = gap * Double(min(settings.width, settings.height)) / Double(settings.height)
            let h = (1 - space) * share
            return [LayoutCell(x: 0, y: 0, width: 1, height: h),
                    LayoutCell(x: 0, y: h + space, width: 1, height: 1 - h - space)]
        case .camera, .inset:
            return [model.project.pictureInPictureCell(for: clip, corner: corner, size: size,
                    region: mode == .camera ? face : nil, shape: mode == .camera ? shape : .rectangle)]
        case .reset: return []
        }
    }

    private var preview: some View {
        let settings = model.project.settings
        let ratio = CGFloat(settings.width) / CGFloat(settings.height)
        let boxes = cells
        return GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(boxes.indices, id: \.self) { i in
                    let box = boxes[i]
                    let w = geo.size.width * CGFloat(box.width)
                    let h = geo.size.height * CGFloat(box.height)
                    let circle = mode == .camera && shape == .circle
                    let radius = min(w, h) * (circle ? 0.5 : CGFloat(options.roundness) / 2)
                    RoundedRectangle(cornerRadius: radius)
                        .fill([Studio.sky, Studio.mint, Studio.lilac, Studio.gold][i])
                        .frame(width: w, height: h)
                        .overlay {
                            if min(w, h) > 18 { Text("\(i + 1)").bold().foregroundStyle(.black) }
                        }
                        .offset(x: geo.size.width * CGFloat(box.x), y: geo.size.height * CGFloat(box.y))
                }
            }
        }
        .aspectRatio(ratio, contentMode: .fit)
        .frame(height: 110)
        .accessibilityHidden(true)
    }

    private func apply() {
        guard !model.isDragging, model.selection == clip.id, model.project.clip(clip.id) == clip else {
            failure = "The selection changed. Reopen Picture layouts."
            return
        }
        let done: Bool
        switch mode {
        case .inset: done = model.applyPictureInPicture(clip.id, corner: corner, size: size, options: options)
        case .split:
            guard clips.count == split.cellCount else { return }
            done = model.applySplitLayout(split, clipIDs: clips, options: options)
        case .camera: done = model.applyFacecam(clip.id, face: face, corner: corner, size: size, shape: shape, options: options)
        case .stacked:
            guard let face else { return }
            done = model.applyFacecamSplit(clip.id, face: face, faceShare: share, options: options) != nil
        case .reset: done = model.resetLayout(clip.id)
        }
        if done { dismiss() } else { failure = model.message ?? "Couldn’t apply the layout." }
    }
}
