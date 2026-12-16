import EditorCore
import SwiftUI

struct MotionAnalysisButton: View {
    let model: EditorModel
    let clip: Clip
    let video: Bool
    @State private var showing = false

    var body: some View {
        Button {
            model.player.pause()
            showing = true
        } label: {
            Label(video ? "Motion analysis" : "Attach to motion", systemImage: "viewfinder")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton())
        .disabled(model.isDragging)
        .accessibilityIdentifier("motion.analysis")
        .popover(isPresented: $showing) {
            MotionAnalysisPanel(model: model, clip: clip, video: video)
        }
    }
}

private enum MotionAction: String, CaseIterable {
    case steady = "Stabilize"
    case reframe = "Auto reframe"
    case attach = "Attach to motion"

    var kind: AnalysisKind {
        switch self {
        case .steady: return .stabilize
        case .reframe: return .reframe
        case .attach: return .track
        }
    }
}

private struct MotionAnalysisPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: AnalysisProgress
    let clip: Clip
    let video: Bool
    @State private var anchor: Time
    @Environment(\.dismiss) private var dismiss
    @State private var action: MotionAction
    @State private var mode: StabilizationMode
    @State private var smoothing: Double
    @State private var reframe = 50.0
    @State private var autoZoom = false
    @State private var faceHeight = 55.0
    @State private var autoScale: Bool
    @State private var crop: Double
    @State private var limit: Double
    @State private var targetID: UUID?
    @State private var maskID: UUID?
    @State private var box = PictureBox(centerX: 0, centerY: 0, width: 0.25, height: 0.25)
    @State private var frame: UIImage?
    @State private var job: Task<Void, Never>?
    @State private var jobID: UUID?
    @State private var failure: String?
    @State private var review: MediaItem?

    init(model: EditorModel, clip: Clip, video: Bool) {
        self.model = model
        progress = model.analysis
        self.clip = clip
        self.video = video
        _anchor = State(initialValue: model.snappedPlayhead)
        _action = State(initialValue: video ? .steady : .attach)
        _mode = State(initialValue: clip.stabilization?.mode ?? .smooth)
        _smoothing = State(initialValue: clip.stabilization?.smoothness ?? Stabilization.defaultSmoothness)
        _autoScale = State(initialValue: clip.stabilization?.autoScale ?? true)
        _crop = State(initialValue: clip.stabilization?.crop ?? 1)
        _limit = State(initialValue: clip.stabilization?.maxZoom ?? Stabilization.defaultMaxZoom)
    }

    private var sources: [Clip] {
        let project = model.project
        guard clip.range.contains(anchor), let position = project.locate(clip.id) else { return [] }
        return project.tracks.prefix(position.track).reversed().compactMap { track in
            guard track.kind == .video, !track.hidden, let target = track.clip(at: anchor),
                  project.mediaItem(target.mediaID)?.kind == .video else { return nil }
            return target
        }
    }
    private var target: Clip? { sources.first { $0.id == targetID } ?? sources.first }
    private var canReframe: Bool {
        video && model.selection == clip.id && model.reframeTarget(clip.id)?.clip.mediaID == clip.mediaID
    }

    private var canApply: Bool {
        guard job == nil, !progress.isRunning, !model.isDragging else { return false }
        if action == .reframe { return canReframe }
        if action != .attach { return true }
        guard let target else { return false }
        if let maskID { return target.masks.contains { $0.id == maskID } }
        return frame != nil
    }

    var body: some View {
        if let review {
            ShotReview(model: model, item: review, progress: progress)
        } else {
            tools
        }
    }

    private var tools: some View {
        ClipToolPanel(title: "Motion analysis", action: "Apply", enabled: canApply,
                      height: action == .attach ? 462 : (action == .reframe && autoZoom ? 426 : 370),
                      anchored: true, apply: run) {
            if job != nil {
                Text(action.kind.title)
                ProgressView(value: progress.fraction)
                Button("Cancel analysis", action: stop).frame(minHeight: 44)
            } else {
                if video {
                    Picker("Tool", selection: $action) {
                        ForEach(MotionAction.allCases, id: \.self) { tool in
                            Text(tool.rawValue).tag(tool).disabled(tool == .reframe && !canReframe)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("motion.tool")
                }
                switch action {
                case .steady: stabilization
                case .reframe: reframing
                case .attach: attachment
                }
                if video, let item = model.project.mediaItem(clip.mediaID) {
                    Button { review = item } label: {
                        Label("Review source shots", systemImage: "film.stack")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(StudioButton())
                    .disabled(progress.isRunning)
                }
                if progress.isRunning { Text("Another analysis is running.").foregroundStyle(Studio.gold) }
                if action != .reframe, let failure { Text(failure).foregroundStyle(Studio.gold) }
            }
        }
        .onChange(of: action) { _, _ in failure = nil }
        .onDisappear(perform: stop)
    }

    @ViewBuilder private var reframing: some View {
        if canReframe {
            if let failure { Text(failure).foregroundStyle(Studio.gold) }
            slider("Smoothness", $reframe, 0...100, zoom: false)
            Toggle("Auto zoom", isOn: $autoZoom)
                .frame(minHeight: 44)
                .accessibilityIdentifier("reframe.zoom")
                .onChange(of: autoZoom) { _, _ in failure = nil }
            if autoZoom {
                slider("Face height", $faceHeight, 20...90, zoom: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(autoZoom
                     ? "Follows detected faces. Set the target face height as a percentage of the frame. Zoom stops at 4×."
                     : "Fills the frame and follows the subject. Keeps scale and its keyframes.")
                    .foregroundStyle(Studio.muted)
                Text(autoZoom
                     ? "Replaces position and scale keyframes. Removes the motion path."
                     : "Replaces position keyframes. Removes the motion path.")
                    .foregroundStyle(Studio.gold)
                    .accessibilityIdentifier("reframe.warning")
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Select a video clip on an unlocked track.").foregroundStyle(Studio.gold)
        }
    }

    @ViewBuilder private var stabilization: some View {
        Picker("Camera", selection: $mode) {
            ForEach(StabilizationMode.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
        if mode == .smooth { slider("Smoothness", $smoothing, Stabilization.smoothnessRange, zoom: false) }
        if let info = model.stabilizationInfo(clip.id) {
            if info.needsAnalysis || !info.isAnalysed {
                Text("Apply to measure the clip again.").foregroundStyle(Studio.gold)
            } else {
                Toggle("Auto scale", isOn: $autoScale).frame(minHeight: 44)
                slider("Zoom limit", $limit, Stabilization.maxZoomRange, zoom: true)
                if !autoScale { slider("Crop", $crop, Stabilization.cropRange, zoom: true) }
                if info.edgesShow { Text("The current crop can reveal edges.").foregroundStyle(Studio.gold) }
            }
            Button("Remove stabilization", role: .destructive) {
                guard model.selection == clip.id, !model.isDragging else { return }
                model.removeStabilization(clip.id)
                dismiss()
            }
            .frame(minHeight: 44)
            .disabled(progress.isRunning)
        } else {
            Text("Reduces shake with automatic cropping. Adjust zoom after the first pass.")
                .foregroundStyle(Studio.muted)
        }
    }

    @ViewBuilder private var attachment: some View {
        if let target {
            Picker("Follow", selection: Binding(get: { target.id }, set: { id in
                targetID = id
                maskID = nil
                frame = nil
            })) {
                ForEach(sources) { source in
                    let name = model.project.mediaItem(source.mediaID)?.name ?? "Video"
                    let track = model.project.locate(source.id).map { model.project.tracks[$0.track].name } ?? ""
                    Text("\(track) · \(name)").tag(source.id)
                }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            if !target.masks.isEmpty {
                Picker("Region", selection: $maskID) {
                    Text("Choose box").tag(nil as UUID?)
                    ForEach(Array(target.masks.enumerated()), id: \.element.id) { index, mask in
                        Text("\(index + 1) · \(mask.shape.title)").tag(Optional(mask.id))
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
            }
            if maskID == nil {
                VStack(spacing: 4) {
                    if let frame {
                        Text("Drag the box over the subject.").foregroundStyle(Studio.muted)
                        TrackingRegion(image: frame, box: $box)
                        slider("Box size", Binding(get: { box.width }, set: { value in
                            let edge = (1 - value) / 2
                            box = PictureBox(centerX: min(edge, max(-edge, box.centerX)),
                                             centerY: min(edge, max(-edge, box.centerY)), width: value, height: value)
                        }), 0.05...0.8, zoom: true)
                    } else if failure == nil { ProgressView("Loading frame") }
                }
                .task(id: target.id) {
                    failure = nil
                    let result = await model.trackingFrame(of: target, at: anchor)
                    guard !Task.isCancelled else { return }
                    frame = result
                    if result == nil { failure = "Couldn’t load the video frame." }
                }
            }
            Text("Keeps the current offset and replaces position keys during the overlap.")
                .foregroundStyle(Studio.muted)
        } else {
            Text("Place this clip above a video and move the playhead where both clips overlap.")
        }
    }

    private func slider(_ label: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, zoom: Bool) -> some View {
        HStack {
            Text(label)
            Slider(value: binding, in: range, step: zoom ? 0.01 : 1)
                .accessibilityLabel(label)
                .frame(minHeight: 44)
            Text((zoom ? binding.wrappedValue : binding.wrappedValue / 100).formatted(.percent))
                .monospacedDigit()
        }
    }

    private func run() {
        guard canApply, model.selection == clip.id else { return }
        failure = nil
        let source = target
        let runID = UUID()
        jobID = runID
        job = Task { @MainActor in
            guard !Task.isCancelled else { return }
            defer {
                if jobID == runID { job = nil; jobID = nil }
            }
            guard !progress.isRunning else { return }
            let done: Bool
            switch action {
            case .steady:
                if let info = model.stabilizationInfo(clip.id), info.isAnalysed, !info.needsAnalysis {
                    model.adjustStabilization(clip.id) { s in
                        s.smoothness = smoothing
                        s.mode = mode
                        s.maxZoom = limit
                        s.crop = crop
                        s.autoScale = autoScale
                    }
                    done = true
                } else {
                    done = await model.stabilize(clip.id, smoothness: smoothing, mode: mode)
                }
            case .reframe:
                guard canReframe else { return }
                let previous = model.message
                done = await model.autoReframe(clipID: clip.id, smoothness: reframe,
                                               zoom: autoZoom ? faceHeight / 100 : nil)
                if !done, !Task.isCancelled, !progress.isCancelled {
                    failure = model.message ?? "Couldn’t reframe this clip."
                    if model.message != previous { model.message = nil }
                    return
                }
            case .attach:
                guard let source else { return }
                done = await model.attach(clipID: clip.id, toTrackOf: source.id, maskID: maskID,
                                          region: maskID == nil ? box : nil, from: anchor)
            }
            guard !Task.isCancelled else { return }
            if done { dismiss() }
            else if !progress.isCancelled { failure = model.message ?? "Couldn’t finish the analysis." }
        }
    }

    private func stop() {
        guard let job else { return }
        job.cancel()
        let id = action == .attach ? target?.id : clip.id
        if progress.kind == action.kind && progress.clipID == id { model.cancelAnalysis() }
        jobID = nil
        self.job = nil
    }
}

private struct TrackingRegion: View {
    let image: UIImage
    @Binding var box: PictureBox

    var body: some View {
        let ratio = image.size.width / max(1, image.size.height)
        Image(uiImage: image)
            .resizable()
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    let size = geo.size
                    Rectangle()
                        .strokeBorder(Studio.gold, lineWidth: 2)
                        .background(Studio.gold.opacity(0.14))
                        .frame(width: size.width * CGFloat(box.width), height: size.height * CGFloat(box.height))
                        .position(x: size.width * CGFloat(0.5 + box.centerX), y: size.height * CGFloat(0.5 + box.centerY))
                }
            }
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let edge = (1 - box.width) / 2
                        let x = Double(drag.location.x / max(1, geo.size.width)) - 0.5
                        let y = Double(drag.location.y / max(1, geo.size.height)) - 0.5
                        box.centerX = min(edge, max(-edge, x))
                        box.centerY = min(edge, max(-edge, y))
                    })
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 160)
            .accessibilityLabel("Drag the box over the subject")
    }
}
