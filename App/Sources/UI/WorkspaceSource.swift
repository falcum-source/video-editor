import Combine
import EditorCore
import SwiftUI
import UIKit

struct OpenInSource {
    let open: @MainActor (UUID) -> Void
}

private struct OpenInSourceKey: EnvironmentKey {
    static let defaultValue: OpenInSource? = nil
}

extension EnvironmentValues {
    var openInSource: OpenInSource? {
        get { self[OpenInSourceKey.self] }
        set { self[OpenInSourceKey.self] = newValue }
    }
}

struct SourceOpenButton: View {
    @Environment(\.openInSource) private var action
    let id: UUID
    let media: MediaItem
    let name: String

    var body: some View {
        if let action, media.kind == .video || media.kind == .audio {
            Button { action.open(id) } label: {
                Image(systemName: "film").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Studio.sky)
            .accessibilityLabel("Open \(name) in Source")
            .help("Open in Source")
        }
    }
}

/// Owned by one editor window. Only the Source panel observes scrub updates.
@MainActor final class WorkspaceSourceSession: ObservableObject {
    @Published var draft: WorkspaceSourceRange?
    @Published var listen: Int?
    let playback = WorkspaceSourcePlayback()
    let inspection = ProgramInspection()
    private weak var owner: EditorModel?
    private weak var recording: AnyObject?

    @discardableResult
    func open(_ id: UUID, model: EditorModel, keeping targets: SourceEditTargets? = nil) -> Bool {
        guard ProjectItemTransfer.ready(model) else { return false }
        let project = model.rootProject
        let media = project.panel.subclip(id)?.mediaID ?? id
        let initial = model.defaultSourceTargets(for: media)
        guard let item = project.mediaItem(media), let original = model.sourceRecording(media),
              let next = WorkspaceSourceRange(item: id, project: project, path: model.timelinePath,
                                              asset: ObjectIdentifier(original),
                                              targets: targets ?? SourceEditTargets(video: initial.video, audio: initial.audio))
        else {
            model.message = "Choose a recording that’s available and at least one frame long."
            return false
        }
        playback.stop()
        if draft?.item != next.item || recording !== original { inspection.choose(nil) }
        if targets == nil {
            listen = item.audioStreamCount == 1 && !project.censoredMediaIDs.contains(media) ? 0 : nil
        }
        owner = model
        recording = original
        draft = next
        return true
    }

    func current(_ model: EditorModel) -> WorkspaceSourceRange? {
        guard owner === model, let draft, let loaded = model.sourceRecording(draft.media), recording === loaded,
              draft.matches(model.rootProject, path: model.timelinePath, asset: ObjectIdentifier(loaded))
        else { return nil }
        return draft
    }
}

struct WorkspaceSource: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var session: WorkspaceSourceSession
    @ObservedObject private var playback: WorkspaceSourcePlayback
    @StateObject private var verification = WorkspaceSourceVerification()
    @Environment(\.scenePhase) private var phase
    @State private var choosing = false
    @State private var programPlaying = false
    @State private var lowMemory = false

    init(model: EditorModel, session: WorkspaceSourceSession) {
        self.model = model
        self.session = session
        self.playback = session.playback
    }

    var body: some View {
        let selected = session.current(model)
        let current = selected.flatMap { verification.state == .ready($0.asset) ? $0 : nil }
        let available = current != nil && phase == .active && ProjectItemTransfer.ready(model)
        ScrollView {
            VStack(spacing: 0) {
                Button {
                    playback.stop()
                    choosing = true
                } label: {
                    HStack(spacing: 4) {
                        Text(current.map(title) ?? "Choose source").lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Choose source")
                .accessibilityValue(current.map(title) ?? "None")
                Divider()
                if let draft = current, let media = model.rootProject.mediaItem(draft.media) {
                    Text("Original · Unprocessed")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 3)
                    if draft.media != draft.item {
                        Text(media.name).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    let pixels = media.kind == .video ? model.sourcePixels(media.id, asset: draft.asset) : nil
                    let paused = programPlaying || model.player.isPlaying || phase != .active || model.isRecordingVoiceOver
                    if let pixels {
                        Color.black.aspectRatio(16.0 / 9, contentMode: .fit)
                            .overlay {
                                if paused { Text("Preview paused").foregroundStyle(.secondary) }
                                else if playback.active && playback.preview == nil { ProgressView() }
                                else { picture(draft, pixels: pixels) }
                            }
                    } else if media.kind == .video {
                        Text("Source picture unavailable").foregroundStyle(.secondary)
                    }
                    transport(media: media, video: pixels != nil, paused: paused)
                    scrub(draft)
                    marks(draft)
                    Divider()
                    targets(draft, media: media)
                } else {
                    if selected != nil {
                        if verification.state == .changed {
                            Text("Recording changed or unavailable. Relink it in Project media.")
                                .foregroundStyle(.orange).padding(.vertical, 8)
                        } else {
                            ProgressView("Checking source").padding(.vertical, 8)
                        }
                    } else {
                        Text(session.draft == nil ? "Choose video or audio to mark a range." :
                                "Source or sequence changed. Choose a recording again.")
                            .foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                }
            }
            .padding(.horizontal, 4)
            .font(.caption)
            .tint(Studio.sky)
            .disabled(!ProjectItemTransfer.ready(model))
        }
        .accessibilityIdentifier("workspace.source")
        .onReceive(model.player.$isPlaying.removeDuplicates()) { programPlaying = $0 }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            lowMemory = true
        }
        .onChange(of: available) { _, ready in if !ready { playback.stop() } }
        .task(id: selected?.asset) {
            guard let selected else { verification.clear(); return }
            await verification.verify(media: selected.media, asset: selected.asset, library: model.library)
        }
        .onDisappear {
            playback.stop()
            verification.clear()
        }
        .sheet(isPresented: $choosing) {
            SourceChooser(model: model) { id in
                choosing = false
                session.open(id, model: model)
            }
        }
    }

    private var verified: WorkspaceSourceRange? {
        guard let draft = session.current(model), verification.state == .ready(draft.asset) else { return nil }
        return draft
    }

    private func title(_ draft: WorkspaceSourceRange) -> String {
        model.panel.subclip(draft.item)?.name ?? model.rootProject.mediaItem(draft.media)?.name ?? "Choose source"
    }

    private func picture(_ draft: WorkspaceSourceRange, pixels: CGSize) -> some View {
        ProgramPicture(view: session.inspection, pixels: pixels, guides: [], source: true) {
            if let preview = playback.preview {
                preview.allowsHitTesting(false)
            } else {
                let conditions = model.performanceState
                SourceFrame(model: model, mediaID: draft.media, time: draft.rate.time(ofFrame: draft.cursor),
                            asset: draft.asset, pixels: pixels, inspecting: session.inspection.zoom != nil,
                            limited: lowMemory || conditions.backgroundWorkPaused || conditions.reason == .memory)
                    .id(draft.asset)
            }
        } handles: { EmptyView() }
    }

    private func transport(media: MediaItem, video: Bool, paused: Bool) -> some View {
        let streams = model.audioStreams(of: media.id)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                control(playback.active ? "Pause source" : "Play source", playback.active ? "pause.fill" : "play.fill") {
                    if playback.active { playback.stop(); return }
                    guard phase == .active, ProjectItemTransfer.ready(model), let current = verified else { return }
                    playback.start(model: model, media: current.media, marks: current.span,
                                   cursor: current.cursor, stream: session.listen) { [weak session] frame in
                        session?.draft?.seek(frame)
                    }
                }
                .frame(width: video && !streams.isEmpty ? 44 : nil)
                if streams.isEmpty {
                    if video { ProgramZoomMenu(view: session.inspection, source: true).disabled(paused) }
                } else if video {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            listenMenu(streams, nested: false, paused: paused).frame(minWidth: 80)
                            ProgramZoomMenu(view: session.inspection, source: true).disabled(paused)
                        }
                        listenMenu(streams, nested: true, paused: paused)
                    }
                } else {
                    listenMenu(streams, nested: false, paused: paused)
                }
            }
            if case .failed(let reason) = playback.state {
                Text(reason).foregroundStyle(.orange)
            } else if playback.silentRange {
                Text("No sound on this track in the marked range.").foregroundStyle(.secondary)
            } else if media.kind == .audio && session.listen == nil {
                Text("Choose a track to listen.").foregroundStyle(.secondary)
            }
        }
    }

    private func listenMenu(_ streams: [MediaAudioStream], nested: Bool, paused: Bool) -> some View {
        let label = streams.first { $0.index == session.listen }?.label ?? "Off"
        return Menu {
            if nested {
                ProgramZoomMenu(view: session.inspection, nested: true, source: true).disabled(paused)
            }
            Section("Preview only · Edits use project audio settings") {
                Button("Off") { listen(nil) }
                ForEach(streams, id: \.index) { stream in
                    Button(stream.label) { listen(stream.index) }
                }
            }
        } label: {
            VStack(spacing: 1) {
                Text(nested ? "View & listen ▾" : "Listen ▾")
                Text(label).lineLimit(2).truncationMode(.tail)
            }.frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(nested ? "Source zoom and audio" : "Listen to source").accessibilityValue(label)
        .help("Choose a preview track. Edits use project audio settings.")
    }

    private func listen(_ index: Int?) {
        playback.stop()
        session.listen = index
    }

    private func scrub(_ draft: WorkspaceSourceRange) -> some View {
        VStack(spacing: 0) {
            SourceScrubber(clock: playback.clock, draft: draft, active: playback.active) { index in
                playback.stop()
                session.draft?.seek(index)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    steps(draft)
                    markers(draft)
                }
                VStack(spacing: 0) {
                    HStack(spacing: 0) { steps(draft) }
                    HStack(spacing: 0) { markers(draft) }
                }
            }
        }
    }

    @ViewBuilder private func steps(_ draft: WorkspaceSourceRange) -> some View {
        control("Previous source frame", "chevron.left") { step(-1) }
            .disabled(!playback.active && draft.cursor == draft.frames.lowerBound)
        control("Next source frame", "chevron.right") { step(1) }
            .disabled(!playback.active && draft.cursor == draft.frames.upperBound)
    }

    private func step(_ delta: Int64) {
        playback.stop()
        if let cursor = session.draft?.cursor { session.draft?.seek(cursor + delta) }
    }

    @ViewBuilder private func markers(_ draft: WorkspaceSourceRange) -> some View {
        Button { playback.stop(); session.draft?.markIn() } label: {
            Text("In").frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Mark source In")
        .accessibilityValue(draft.rate.timecode(draft.rate.time(ofFrame: draft.first)))
        Button { playback.stop(); session.draft?.markOut() } label: {
            Text("Out").frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Mark source Out")
        .accessibilityValue(draft.rate.timecode(draft.rate.time(ofFrame: draft.last)))
    }

    private func control(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16))
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }.accessibilityLabel(title).help(title)
    }

    private func marks(_ draft: WorkspaceSourceRange) -> some View {
        let rate = draft.rate
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { boundaries(draft) }.fixedSize()
                VStack(spacing: 2) { boundaries(draft) }
            }
            .monospacedDigit()
            Text("Duration " + rate.timecode(draft.span.duration)).monospacedDigit().foregroundStyle(.secondary)
            if draft.media == draft.item {
                HStack(spacing: 0) {
                    Button { save(clear: false) } label: {
                        Text(draft.saved ? "Saved" : "Save marks")
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.disabled(draft.saved)
                    control("Clear saved marks", "xmark") { save(clear: true) }
                        .disabled(!draft.canClear)
                }
            } else {
                Text("Subclip · Temporary marks").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func boundaries(_ draft: WorkspaceSourceRange) -> some View {
        Text("In " + draft.rate.timecode(draft.rate.time(ofFrame: draft.first)))
        Text("Out " + draft.rate.timecode(draft.rate.time(ofFrame: draft.last)))
    }

    private func save(clear: Bool) {
        playback.stop()
        guard ProjectItemTransfer.ready(model), let draft = verified, draft.item == draft.media else { return }
        let saved = model.editProject(clear ? "Clear source marks" : "Save source marks") { p in
            if clear { p.clearSourceMarks(draft.media) }
            else { try SourceEditTargets.save(draft.span, mediaID: draft.media, in: &p) }
        }
        if saved, session.open(draft.item, model: model, keeping: draft.targets) { session.draft?.seek(draft.cursor) }
    }

    private func targets(_ draft: WorkspaceSourceRange, media: MediaItem) -> some View {
        let p = model.project
        let warning = draft.targets.warning(in: p, mediaID: media.id)
        let speed = SourceEditTargets.fitSpeed(draft.span, in: p)
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { targetMenus(draft, media: media, project: p) }.fixedSize()
                VStack(spacing: 0) { targetMenus(draft, media: media, project: p) }
            }
            if draft.targets.audio != nil && p.settings.audioStreamLayout == .separate && media.audioStreamCount > 1 {
                Text("\(media.audioStreamCount) streams start at this track and continue on unlocked tracks.")
                    .foregroundStyle(.secondary)
            }
            if let warning { Text(warning).foregroundStyle(.orange) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { edits(speed) }.fixedSize()
                VStack(spacing: 0) { edits(speed) }
            }
            .disabled(warning != nil)
            if let speed {
                Text(Project.speedRange.contains(speed)
                     ? "Fit · " + speed.formatted(.percent.precision(.fractionLength(0...2)))
                     : "Fit speed must be 5% to 2,000%.").foregroundStyle(.secondary)
            } else {
                Text("Set timeline In and Out to fit.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func targetMenus(_ draft: WorkspaceSourceRange, media: MediaItem, project p: Project) -> some View {
        if Project.fits(media, on: .video) {
            track("Video", tracks: p.videoTracks, selection: \.video, draft: draft)
        }
        if Project.fits(media, on: .audio) {
            track("Audio", tracks: p.audioTracks, selection: \.audio, draft: draft)
        }
    }

    private func track(_ name: String, tracks: [Track], selection: WritableKeyPath<SourceEditTargets, UUID?>,
                       draft: WorkspaceSourceRange) -> some View {
        let id = draft.targets[keyPath: selection]
        let prefix = name == "Video" ? "V" : "A"
        let number = tracks.firstIndex { $0.id == id }.map { prefix + String($0 + 1) }
        let value = number ?? (id == nil ? "Off" : "Unavailable")
        return Menu {
            Button("Off") { session.draft?.targets[keyPath: selection] = nil }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                Button(prefix + String(index + 1) + " · " + track.name + (track.locked ? " · Locked" : "")) {
                    session.draft?.targets[keyPath: selection] = track.id
                }.disabled(track.locked)
            }
        } label: {
            HStack(spacing: 3) {
                Text(name + "  " + value)
                Image(systemName: "chevron.down")
            }.frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(name + " target").accessibilityValue(value)
    }

    @ViewBuilder private func edits(_ speed: Double?) -> some View {
        Button { place(.insert) } label: { Text("Insert").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
        Button { place(.overwrite) } label: { Text("Overwrite").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
        Button { place(.overwrite, fit: true) } label: { Text("Fit to fill").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .disabled(!(speed.map { Project.speedRange.contains($0) } ?? false))
    }

    private func place(_ mode: SourceEditMode, fit: Bool = false) {
        playback.stop()
        guard ProjectItemTransfer.ready(model), let draft = verified,
              draft.targets.warning(in: model.project, mediaID: draft.media) == nil,
              SourceEditTargets.contains(draft.span, item: draft.item, in: model.rootProject) else { return }
        if fit {
            guard let speed = SourceEditTargets.fitSpeed(draft.span, in: model.project),
                  Project.speedRange.contains(speed) else { return }
        }
        model.player.pause()
        let firstVideo = model.timelinePath.isEmpty && model.project.isEmpty
        if model.sourceEditItem(draft.item, marks: draft.span, mode: mode, videoTrack: draft.targets.video,
                                audioTrack: draft.targets.audio, fitToFill: fit),
           firstVideo, let matched = draft.afterMatchingFirstVideo(in: model.rootProject) {
            session.draft = matched
        }
    }
}

private struct SourceScrubber: View {
    @ObservedObject var clock: WorkspaceSourceClock
    let draft: WorkspaceSourceRange
    let active: Bool
    let seek: (Int64) -> Void

    var body: some View {
        let index = active ? clock.frame : draft.cursor
        let range = draft.frames
        let timecode = draft.rate.timecode(draft.rate.time(ofFrame: index))
        Text(timecode).monospacedDigit().foregroundStyle(Studio.sky)
        if range.lowerBound < range.upperBound {
            Slider(value: Binding(get: { Double(index) }, set: { seek(Int64($0.rounded())) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .frame(minHeight: 44)
                .accessibilityLabel("Source frame")
                .accessibilityValue(timecode)
        }
    }
}

private struct SourceChooser: View {
    @ObservedObject var model: EditorModel
    let open: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var items: [PanelItem] = []
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { item in
                Button { open(item.id) } label: {
                    VStack(alignment: .leading) {
                        Text(item.name)
                        Text((item.isSubclip ? "Subclip" : item.kind == .audio ? "Audio" : "Video") +
                             " · " + model.rootProject.settings.frameRate.timecode(item.duration))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Choose " + item.name)
            }
            .overlay { if items.isEmpty { Text("Add video or audio to the project.") } }
            .navigationTitle("Choose source")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task(id: model.rootProject) {
                let project = model.rootProject
                let result = await Task.detached {
                    project.panelItems().filter { ($0.kind == .video || $0.kind == .audio) && $0.sourceRange != nil }
                }.value
                if !Task.isCancelled { items = result }
            }
        }
    }
}
