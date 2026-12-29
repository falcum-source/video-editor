import Combine
import EditorCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct ExtendSelectionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var extendingClipSelection: Bool {
        get { self[ExtendSelectionKey.self] }
        set { self[ExtendSelectionKey.self] = newValue }
    }
}

struct EditorTimeline: UIViewRepresentable {
    @ObservedObject var model: EditorModel
    @Binding var duckingTrack: Track?
    @SceneStorage("timeline.directTrackButtons") private var directTrackButtons = true

    @EnvironmentObject private var zoom: TimelineZoom
    let openCut: (UUID) -> Void

    func makeUIView(context: Context) -> TimelineSurface { TimelineSurface(frame: .zero) }
    func updateUIView(_ view: TimelineSurface, context: Context) {
        view.attach(zoom)
        view.openCut = openCut
        view.duckingTrack = $duckingTrack
        view.setTrackButtons($directTrackButtons)
        view.update(model)
        view.extendingSelection = context.environment.extendingClipSelection
    }
}

final class TimelineSurface: UIView, UIScrollViewDelegate {
    var openCut: ((UUID) -> Void)?
    var duckingTrack: Binding<Track?>?
    private var cuts: [UUID: UIButton] = [:]
    private var cutWindow: TimelineCutWindow?
    private var windows: [UUID: [TimeRange]] = [:]
    private let scroll = TimelineScroll()
    private let headers = UIView()
    private var trackButtons: Binding<Bool>?
    private var directTrackButtons = true
    private var headerMode: TrackHeaderMode?
    private var headerStates: [TrackHeaderState] = []
    private var headersChanged = true
    private let dropGuide = TimelineDropGuide()
    private var effectHover: (point: CGPoint, selection: UUID?, target: TimelineEffectTarget?)?
    private lazy var effectOutline: UIView = {
        let view = UIView()
        view.isUserInteractionEnabled = false
        let sky = UIColor(red: 0.49, green: 0.75, blue: 1, alpha: 1)
        view.layer.borderColor = sky.cgColor
        view.layer.borderWidth = 2
        view.backgroundColor = sky.withAlphaComponent(0.18)
        return view
    }()
    private var dropKind: TrackKind?
    private var dropCount = 0
    private var mediaHover: (point: CGPoint, token: UUID, landing: TimelineMediaDrop.Landing?)?
    private let ruler = TimelineRuler()
    private let renderStrip = TimelineRenderStrip()
    private let addMarker = UIButton(type: .system)
    private let markers = MarkerRibbon()
    private let playhead = TimelinePlayhead()
    private var rowHeight: CGFloat { traitCollection.userInterfaceIdiom == .pad ? 70 : 92 }
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var rows: [Track] = []
    private var media: [UUID: MediaItem] = [:]
    private var sound = ClipSoundIndex([])
    private var visible: [UUID: TimelineClip] = [:]
    private var clipWindow: TimelineClipWindow?
    private var selection: UUID?
    private var handleClip: Clip?
    var extendingSelection = false {
        didSet {
            guard oldValue != extendingSelection else { return }
            if !extendingSelection { dismissMarquee() }
            positionHandles()
        }
    }
    private var explicitSelection = Set<UUID>()
    private var activeGroups = Set<UUID>()
    private var marqueeStart: CGPoint?
    private let marquee = UIView()
    private var orderedSelection: [UUID] = []
    private var selectedIDs = Set<UUID>()
    private var pool: [TimelineClip] = []
    private var subscription: AnyCancellable?
    private var playbackStart: AnyCancellable?
    private var reopenedMedia: AnyCancellable?
    private var changedMedia = Set<UUID>()
    private weak var model: EditorModel?
    private var project: Project?
    private var opened = false
    private var position = Time.zero
    private var updating = false
    private var zoomStart: CGFloat?
    private var pinchVisibility = TimelinePinchVisibility()
    private var pinchRows: [Int: Range<Int>] = [:]
    private weak var zoom: TimelineZoom?
    private var scrubbing = false
    private var sendingScrub = false
    private var gesture: TimelineDrag?
    private var lastEditPreview: TimelineDrag.Preview?
    private var lastEditApplied = false
    private var editSession: TimelineDragSession?
    private var edgeScroll: TimelineEdgeScroll?
    private var edgeLink: CADisplayLink?
    private var lastEdgeTick: CFTimeInterval?
    private weak var activeRecognizer: UIGestureRecognizer? {
        didSet {
            // The trim and fade handles sit outside the scroll view. Keep a second finger
            // from scrubbing or pinching under them. Clip long presses need the scroll view.
            scroll.isUserInteractionEnabled = !(activeRecognizer is UIPanGestureRecognizer)
            headers.isUserInteractionEnabled = activeRecognizer == nil
            markers.isUserInteractionEnabled = activeRecognizer == nil
            trimMenu.isEnabled = activeRecognizer == nil
        }
    }
    private lazy var startHandle = makeHandle(true)
    private lazy var endHandle = makeHandle(false)
    private lazy var fadeIn = makeFadeHandle(true)
    private lazy var fadeOut = makeFadeHandle(false)
    private var fading: (clip: Clip, incoming: Bool)?
    private let ghost = UIView()
    private let trimMenu = UIButton(type: .system)
    private let trimReadout = TrimReadout()
    private var tool = TimelineTool.select
    private var copyOnDrag = false
    private var placement: TimelinePlacement?
    private var placementPreview: TimelinePlacement.Preview?
    private lazy var optionPress = UILongPressGestureRecognizer(target: self, action: #selector(editGesture(_:)))
    private lazy var bodyHandle = makeHandle(false, body: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDeactivating(_:)),
                                               name: UIScene.willDeactivateNotification, object: nil)
        backgroundColor = UIColor(Studio.canvas)
        addInteraction(UIDropInteraction(delegate: self))
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.bounces = false
        scroll.isDirectionalLockEnabled = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.accessibilityIdentifier = "editor.timeline"
        scroll.panGestureRecognizer.maximumNumberOfTouches = 1
        scroll.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        let move = UILongPressGestureRecognizer(target: self, action: #selector(editGesture(_:)))
        move.minimumPressDuration = 0.35
        scroll.addGestureRecognizer(move)
        optionPress.minimumPressDuration = 0
        optionPress.delegate = self
        scroll.addGestureRecognizer(optionPress)
        move.require(toFail: optionPress)
        scroll.panGestureRecognizer.require(toFail: move)
        ghost.isUserInteractionEnabled = false
        ghost.isHidden = true
        ghost.clipsToBounds = true
        scroll.addSubview(ghost)
        headers.clipsToBounds = true
        ruler.backgroundColor = UIColor(Studio.panel)
        addMarker.tintColor = UIColor(Studio.gold)
        ruler.contentMode = .redraw
        ruler.addSubview(renderStrip)
        ruler.addSubview(markers)
        addMarker.setImage(UIImage(systemName: "bookmark.fill"), for: .normal)
        addMarker.accessibilityLabel = "Add marker"
        addMarker.accessibilityHint = "Marks the current frame. Tap the marker to name or recolour it."
        addMarker.addAction(UIAction { [weak self] _ in
            guard let self, let model = self.model, !model.isDragging, let marker = model.addMarker() else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            let code = self.scale.rate.timecode(marker.time)
            UIAccessibility.post(notification: .announcement, argument: "Marker added at \(code)")
        }, for: .touchUpInside)
        addSubview(addMarker)
        trimMenu.showsMenuAsPrimaryAction = true
        trimMenu.accessibilityLabel = "Trim tool"
        addSubview(trimMenu)
        chooseTool(.select)
        playhead.isOpaque = false
        playhead.contentMode = .redraw
        playhead.isUserInteractionEnabled = false
        [scroll, headers, ruler, playhead, startHandle, endHandle, bodyHandle, fadeIn, fadeOut, trimReadout]
            .forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func chooseTool(_ choice: TimelineTool, copy: Bool = false) {
        guard gesture == nil, fading == nil, model?.isDragging != true else { return }
        if let zoom {
            guard zoom.surface === self else { return }
            let selection = copy ? nil : choice
            if zoom.trimSelection.selected != selection { zoom.trimSelection.selected = selection }
        }
        tool = choice
        copyOnDrag = copy
        var style = UIButton.Configuration.plain()
        let duplicate = UIAction(title: "Copy on drag", image: UIImage(systemName: "plus.square.on.square"),
                                 state: copy ? .on : .off) { [weak self] _ in
            self?.chooseTool(.select, copy: !copy)
        }
        duplicate.subtitle = "Hold a clip and drag it to empty space"
        style.image = copy ? duplicate.image : UIImage(systemName: choice.symbol)
        style.imagePlacement = .top
        style.title = copy ? "Copy" : choice.rawValue
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var values = attributes
            values.font = UIFont.systemFont(ofSize: 10, weight: .semibold)
            return values
        }
        style.contentInsets = .zero
        style.baseForegroundColor = copy ? .systemMint : (choice == .select ? .label : .systemYellow)
        trimMenu.configuration = style
        trimMenu.accessibilityValue = style.title
        trimMenu.accessibilityHint = copy ? duplicate.subtitle : choice.instruction
        trimMenu.menu = UIMenu(title: "Timeline tools", children: TimelineTool.allCases.map { option in
            let action = UIAction(title: option.rawValue, image: UIImage(systemName: option.symbol),
                                  state: option == choice && !copy ? .on : .off) { [weak self] _ in
                self?.chooseTool(option)
            }
            action.subtitle = option.instruction
            action.accessibilityLabel = option.rawValue
            action.accessibilityHint = option.instruction
            return action
        } + [duplicate])
        updateHandleLabels(rate: scale.rate)
        positionHandles()
    }

    func update(_ model: EditorModel) {
        // The drag preview follows the finger without rebuilding media views at every frame.
        if gesture != nil || fading != nil {
            guard editSession?.accepts(model) != true else { return }
            cancelTimelineTouches()
        }
        let changed = self.model !== model
        if changed {
            renderStrip.observe(model)
            self.model = model
            reopenedMedia = model.waveforms.observeReopenedMedia { [weak self] item in
                guard let self, self.media[item.id]?.fileName == item.fileName else { return }
                self.changedMedia.insert(item.id)
                if self.canRefreshMedia { self.setNeedsLayout() }
            }
            // The initial position is set with the new scale below. The clock sends subsequent
            // positions on main, before its stored value changes, so use the emitted time directly.
            subscription = model.player.clock.$time.dropFirst().sink { [weak self] time in
                self?.followPlayer(time)
            }
            playbackStart = model.player.$isPlaying.removeDuplicates().sink { [weak self] playing in
                guard playing, let self, self.scrubbing else { return }
                // Momentum after lifting a finger must not submit a new seek over Play.
                self.scrubbing = false
                self.scroll.setContentOffset(self.scroll.contentOffset, animated: false)
                self.positionHandles()
                if self.zoom?.hasRequests == true || !self.changedMedia.isEmpty { self.setNeedsLayout() }
            }
        }
        let current = model.project
        let sameMedia = !changed && opened == model.isOpen && sharesMedia(with: current)
        let remount = !sameMedia || project?.tracks != current.tracks
        // The primary clip can stay the same while other clips enter or leave the selection.
        if remount || selection != model.selection || explicitSelection != model.selectedClipIDs {
            if selection != model.selection { clearEffectHover() }
            selection = model.selection
            // A scroll tick must not look up the same clip across the whole project.
            handleClip = model.selectedClip
            updateHandleLabels(rate: current.settings.frameRate)
            explicitSelection = model.selectedClipIDs
            orderedSelection = model.selectedIDs
            selectedIDs = Set(orderedSelection)
            if !remount {
                for (id, clip) in visible {
                    let selected = selectedIDs.contains(id)
                    if clip.isSelected != selected { clip.isSelected = selected }
                }
            }
        }
        if remount || project != current {
            if let mediaHover, remount || zoom?.projectDrag?.token != mediaHover.token ||
                zoom?.projectDrag?.source.project != model.rootProject {
                clearMediaHover()
            }
            clearEffectHover()
            dismissMarquee()
            project = current
            scale.duration = current.duration
            position = model.player.time.clamped(.zero, scale.duration)
            setNeedsLayout()
        } else if !changedMedia.isEmpty, canRefreshMedia {
            setNeedsLayout()
        }
        if remount {
            let previous = rows, previousSound = sound, previousWindows = windows
            opened = model.isOpen
            addMarker.isEnabled = model.isOpen
            markers.model = model
            rows = Array(current.videoTracks.reversed()) + current.audioTracks
            sound = ClipSoundIndex(rows)
            media = Dictionary(current.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            scale.rate = current.settings.frameRate
            // A group with a single remaining member has no badge. Index once, never during scrolling.
            activeGroups.removeAll(keepingCapacity: true)
            var seen = Set<UUID>()
            for row in rows {
                for clip in row.clips {
                    if let id = clip.groupID, !seen.insert(id).inserted { activeGroups.insert(id) }
                }
            }
            headersChanged = true
            windows.removeAll(keepingCapacity: true)
            for track in rows {
                for transition in model.playedTransitions(onTrack: track.id) {
                    windows[transition.outgoing.id, default: []].append(transition.window)
                    windows[transition.incoming.id, default: []].append(transition.window)
                }
            }
            var stale = Set(visible.keys)
            if sameMedia, let clipWindow, zoomStart == nil {
                retainUnchanged(in: clipWindow, from: previous, sound: previousSound,
                                windows: previousWindows, stale: &stale)
            }
            recycle(stale)
            changedMedia.removeAll()
        }
        positionHandles()
    }

    // Markers, range marks and bin edits still update the snapshot and ruler.
    // Leave visible thumbnail and waveform requests attached to unchanged clips.
    private func sharesMedia(with current: Project) -> Bool {
        guard let project else { return false }
        return project.id == current.id && project.focusedSequence == current.focusedSequence &&
            project.settings == current.settings && project.media == current.media
    }

    // A cut shifts the indices of every later clip. Walk the two mounted
    // slices in time order so those clips keep their images and waveforms.
    private func retainUnchanged(in window: TimelineClipWindow, from previous: [Track],
                                 sound oldSound: ClipSoundIndex, windows oldWindows: [UUID: [TimeRange]],
                                 stale: inout Set<UUID>) {
        for i in window.rows where rows.indices.contains(i) && previous.indices.contains(i) {
            let row = rows[i], old = previous[i]
            var attributes = old
            attributes.clips = row.clips
            guard attributes == row else { continue }
            var prior = scale.visible(old.clips, in: window.span).startIndex
            for index in scale.visible(row.clips, in: window.span).indices {
                let clip = row.clips[index]
                while prior < old.clips.count && old.clips[prior].start < clip.start { prior += 1 }
                // Neighbours, other tracks and restored files can change a
                // cut button, transition, group badge or linked sound alone.
                guard prior < old.clips.count, old.clips[prior] == clip,
                      let view = visible[clip.id], !changedMedia.contains(clip.mediaID),
                      old.acceptsIncomingTransition(at: prior) == row.acceptsIncomingTransition(at: index),
                      oldWindows[clip.id] == windows[clip.id],
                      view.grouped == (clip.groupID.map(activeGroups.contains) ?? false),
                      oldSound.playsOwnSound(clip, on: row.kind, item: media[clip.mediaID]) ==
                        sound.playsOwnSound(clip, on: row.kind, item: media[clip.mediaID]) else { continue }
                stale.remove(clip.id)
                let selected = selectedIDs.contains(clip.id)
                if view.isSelected != selected { view.isSelected = selected }
            }
        }
    }

    func setTrackButtons(_ preference: Binding<Bool>) {
        trackButtons = preference
        if directTrackButtons != preference.wrappedValue {
            directTrackButtons = preference.wrappedValue
            setNeedsLayout()
        }
    }

    private func updateHeaders(mode: TrackHeaderMode) {
        guard headersChanged || mode != headerMode else { return }
        let next = headersChanged ? rows.indices.map { TrackHeaderState(rows, at: $0) } : headerStates
        if headerMode != mode {
            addMarker.setTitle(mode == .expanded ? " Marker" : nil, for: .normal)
            addMarker.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        }
        let previous = headers.subviews
        for extra in previous.dropFirst(rows.count) { extra.removeFromSuperview() }
        for index in rows.indices {
            if previous.indices.contains(index) {
                if headerMode == mode && headerStates[index] == next[index] { continue }
                previous[index].removeFromSuperview()
            }
            headers.insertSubview(header(at: index, state: next[index], mode: mode), at: index)
        }
        headerStates = next
        headerMode = mode
        headersChanged = false
    }

    private func header(at index: Int, state: TrackHeaderState, mode: TrackHeaderMode) -> UIView {
        let track = rows[index]
        let button = TimelineTrackButton(track: track, role: .menu)
        func toggle(_ name: String, _ key: WritableKeyPath<Track, Bool>) -> UIAction {
            let id = track.id
            return UIAction(title: name, state: track[keyPath: key] ? .on : .off) { [weak self] _ in
                guard let self, let model = self.model, model.isOpen, !model.retired,
                      !model.isDragging, !model.isRecordingVoiceOver, self.zoomStart == nil else { return }
                model.edit(name) { project in
                    guard let index = project.tracks.firstIndex(where: { $0.id == id }) else { return }
                    project.tracks[index][keyPath: key].toggle()
                }
            }
        }
        var actions = [toggle("Mute", \.muted), toggle("Lock", \.locked)]
        if track.kind == .video { actions.insert(toggle("Hide", \.hidden), at: 1) }
        if track.kind == .audio {
            let id = track.id
            actions.append(UIAction(title: "Auto duck", image: UIImage(systemName: "waveform")) { [weak self] _ in
                guard let self, let model = self.model, model.isOpen, !model.isDragging,
                      let current = model.project.track(id) else { return }
                model.player.pause()
                self.duckingTrack?.wrappedValue = current
            })
        }
        let trackID = track.id
        let close = UIAction(title: "Close gaps on \(track.name)", image: UIImage(systemName: "arrow.left.to.line"),
                             attributes: state.closeGaps ? [] : .disabled) { [weak self] _ in
            guard let model = self?.model, model.isOpen else { return }
            model.closeGaps(on: trackID)
        }
        close.subtitle = "Includes the leading gap. Linked and sync-locked tracks follow."
        close.accessibilityLabel = close.title
        close.accessibilityHint = close.subtitle
        // Prioritise the available edit before the track toggles on a short screen.
        if close.attributes.contains(.disabled) { actions.append(close) }
        else { actions.insert(close, at: 0) }
        // The rows are already grouped by kind. Only adjacent tracks
        // can swap, so don't scan every row again for each menu.
        for direction in [-1, 1] where (direction == -1 ? state.moveUp : state.moveDown) {
            let name = direction == -1 ? "Move track up" : "Move track down"
            let offset = track.kind == .video ? -direction : direction
            actions.append(UIAction(title: name) { [weak self] _ in
                guard let model = self?.model, !model.isDragging else { return }
                model.edit(name) { try $0.moveTrack(trackID, by: offset) }
            })
        }
        if mode != .compact {
            let expanded = mode == .expanded
            let title = expanded ? "Compact track headers" : "Show track buttons"
            actions.append(UIAction(title: title, image: UIImage(systemName: "rectangle.split.3x1")) { [weak self] _ in
                guard let self, self.headerMode == mode, self.canRefreshMedia else { return }
                self.trackButtons?.wrappedValue = !expanded
            })
        }
        button.menu = UIMenu(title: track.name.count > 2 ? track.name : "", children: actions)
        let on = track.syncLocked
        let sync = TimelineTrackButton(track: track, role: .sync)
        sync.addAction(UIAction { [weak self] _ in
            self?.model?.setTrackSyncLocked(trackID, !on)
        }, for: .touchUpInside)
        guard mode == .expanded else { return TimelineTrackRow([button, sync]) }
        let output = TimelineTrackButton(track: track, role: .output)
        let lock = TimelineTrackButton(track: track, role: .lock)
        let visibility = track.kind == .video ? toggle("Hide", \.hidden) : toggle("Mute", \.muted)
        output.addAction(visibility, for: .touchUpInside)
        lock.addAction(toggle("Lock", \.locked), for: .touchUpInside)
        return TimelineTrackRow([button, sync, output, lock])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updating = true
        let mode = TrackHeaderMode(width: bounds.width, pad: traitCollection.userInterfaceIdiom == .pad,
                                   direct: directTrackButtons)
        updateHeaders(mode: mode)
        let gutter = mode.gutter(width: bounds.width)
        let height = max(0, bounds.height - 44)
        trimMenu.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        addMarker.frame = CGRect(x: 44, y: 0, width: gutter - 44, height: 44)
        trimReadout.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 44)
        headers.frame = CGRect(x: 0, y: 44, width: gutter, height: height)
        scroll.frame = CGRect(x: gutter, y: 44, width: max(0, bounds.width - gutter), height: height)
        ruler.frame = CGRect(x: gutter, y: 0, width: scroll.bounds.width, height: 44)
        renderStrip.frame = CGRect(x: 0, y: ruler.bounds.height - 4, width: ruler.bounds.width, height: 4)
        markers.frame = ruler.bounds
        playhead.frame = CGRect(x: scroll.frame.midX - 6, y: 0, width: 12, height: bounds.height)
        for (i, header) in headers.subviews.enumerated() {
            header.frame = CGRect(x: 0, y: CGFloat(i) * rowHeight, width: gutter, height: rowHeight - 2)
        }
        if let zoom, zoom.hasRequests, let model {
            let ready = window != nil && canZoom && project?.focusedSequence == model.timelinePath.last
            let steps = zoom.takeRequests(for: self, in: model, ready: ready)
            if !steps.isEmpty {
                for step in steps { applyZoom(step) }
                recycle(Set(visible.keys))
            }
        }
        scroll.contentSize = CGSize(width: scroll.bounds.width + scale.x(scale.duration),
                                    height: CGFloat(rows.count) * rowHeight)
        // Keep the temporary viewport through SwiftUI layout passes during an edit.
        let x = edgeScroll == nil ? scale.x(position) : scroll.contentOffset.x
        let y = min(scroll.contentOffset.y, max(0, scroll.contentSize.height - height))
        scroll.contentOffset = CGPoint(x: x, y: y)
        updating = false
        if let edgeScroll, edgeScroll.viewport != scroll.frame { finishEdit(cancel: true) }
        paint()
    }

    private func followPlayer(_ time: Time) {
        guard gesture == nil, fading == nil, zoomStart == nil, !sendingScrub else { return }
        let next = time.clamped(.zero, scale.duration)
        guard next != position else { return }
        if scrubbing {
            // A live drag owns the playhead. After lift, a jump or frame step
            // must stop momentum before the next scroll tick replaces the seek.
            guard scroll.isDecelerating, !scroll.isTracking, !scroll.isDragging else { return }
            position = next
            finishScrub()
            return
        }
        position = next
        scroll.contentOffset.x = scale.x(position)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrubbing = true
        positionHandles()
        model?.player.pause()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !updating else { return }
        if scrubbing && zoomStart == nil {
            let time = scale.time(scroll.contentOffset.x)
            if time != position {
                position = time
                // The clock echoes this synchronously, sometimes clamped to a shorter preview.
                sendingScrub = true
                model?.editorScrub(time)
                sendingScrub = false
            }
        }
        paint()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScrub() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrub() }

    private func finishScrub() {
        guard scrubbing else { return }
        scrubbing = false
        positionHandles()
        scroll.setContentOffset(CGPoint(x: scale.x(position), y: scroll.contentOffset.y), animated: false)
        if zoom?.hasRequests == true || !changedMedia.isEmpty { setNeedsLayout() }
    }

    func attach(_ controls: TimelineZoom) {
        guard zoom !== controls else { return }
        zoom = controls
        controls.surface = self
        let selected = controls.trimSelection.selected
        if selected != tool || copyOnDrag {
            chooseTool(selected ?? .select, copy: selected == nil)
        }
        if let saved = controls.lastScale { scale.pointsPerSecond = saved }
    }

    private var canZoom: Bool {
        gesture == nil && fading == nil && !scrubbing && zoomStart == nil &&
            scale.duration > .zero && scroll.bounds.width > 0
    }

    func changeZoom(_ step: TimelineZoom.Step) {
        if scrubbing, let model, let zoom, zoom.surface === self {
            // A second finger can tap Fit while a swipe is still moving.
            // Apply it at the final playhead, just like a keyboard shortcut.
            zoom.request(step, in: model)
            return
        }
        guard canZoom else { return }
        model?.player.pause()
        applyZoom(step)
        recycle(Set(visible.keys))
        setNeedsLayout()
    }

    private func applyZoom(_ step: TimelineZoom.Step) {
        let fit = scale.fittedScale(width: scroll.bounds.width, around: position)
        switch step {
        case .fit: scale.pointsPerSecond = fit
        case .wider: scale.zoom(from: scale.pointsPerSecond, by: 1.5)
        case .narrower:
            let minimum = min(4, fit, scale.pointsPerSecond)
            scale.pointsPerSecond = max(minimum, scale.pointsPerSecond / 1.5)
        }
        zoom?.lastScale = scale.pointsPerSecond
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            model?.player.pause()
            scrubbing = false
            clearEffectHover()
            zoomStart = scale.pointsPerSecond
            // During the gesture only existing views stretch. A zoom-out can reveal
            // thousands of edits which are not mounted until the final full paint.
            pinchRows.removeAll(keepingCapacity: true)
            if let clipWindow {
                for index in clipWindow.rows {
                    pinchRows[index] = scale.visible(rows[index].clips, in: clipWindow.span).indices
                }
            }
            positionHandles()
        case .changed:
            guard let initial = zoomStart else { return }
            // Keep the frame under the playhead, even when fingers move off centre.
            let previous = scale.pointsPerSecond
            scale.zoom(from: initial, by: gesture.scale)
            if previous != scale.pointsPerSecond { setNeedsLayout() }
        default:
            zoomStart = nil
            zoom?.lastScale = scale.pointsPerSecond
            recycle(Set(visible.keys))
            setNeedsLayout()
        }
    }

    private func recycle(_ stale: Set<UUID>, pinching: Bool = false) {
        let ids = pinchVisibility.recyclable(stale, pinching: pinching) { [visible] id, hidden in
            visible[id]?.isHidden = hidden
        }
        clipWindow = nil
        // Freshly mounted clips need their selection dimmed, even at the same offset.
        placementPreview = nil
        // Hidden cuts stay hidden through a pinch, even when the mounted set changes.
        if cutWindow?.enabled != false { cutWindow = nil }
        for id in ids {
            guard let view = visible.removeValue(forKey: id) else { continue }
            cuts.removeValue(forKey: id)?.removeFromSuperview()
            view.removeFromSuperview()
            if pool.count < 64 { pool.append(view) }
        }
    }

    private var canRefreshMedia: Bool {
        gesture == nil && fading == nil && zoomStart == nil && !scrubbing && model?.isDragging != true
    }

    private func paint() {
        guard let model, scroll.bounds.width > 0 else { return }
        headers.bounds.origin.y = scroll.contentOffset.y
        let padding = scroll.bounds.width / 2
        let left = scroll.contentOffset.x - padding
        ruler.update(scale, left: left)
        renderStrip.update(scale, left: left)
        markers.update(project?.markers ?? model.project.markers, scale: scale, left: left)
        // UIKit scrolls existing clip views. Handles and cut buttons still follow every offset.
        defer {
            positionHandles()
            if let point = effectHover?.point { updateEffectHover(at: point) }
            if let point = mediaHover?.point { updateMediaHover(at: point) }
        }
        let window = TimelineClipWindow(bounds: scroll.bounds, rowHeight: rowHeight,
                                        rowCount: rows.count, pointsPerSecond: scale.pointsPerSecond,
                                        previous: clipWindow)
        // A same-name restore leaves the project and scroll position unchanged.
        // Refresh both picture and sound of those sources in this mounted window.
        let refreshing = !changedMedia.isEmpty && canRefreshMedia
        guard window != clipWindow || refreshing else { return }
        var stale = Set(visible.keys)
        for index in window.rows {
            let row = rows[index]
            let y = CGFloat(index) * rowHeight
            let mounted = zoomStart == nil ? nil : (pinchRows[index] ?? 0..<0)
            for clipIndex in scale.visible(row.clips, in: window.span, limitingTo: mounted).indices {
                let clip = row.clips[clipIndex]
                if zoomStart != nil && visible[clip.id] == nil { continue }
                guard let item = media[clip.mediaID] else { continue }
                stale.remove(clip.id)
                let start = max(window.span.lowerBound, scale.x(clip.start))
                let end = min(window.span.upperBound, scale.x(clip.end))
                let frame = CGRect(x: padding + start, y: y + 2, width: max(1, end - start), height: rowHeight - 4)
                let view = visible[clip.id] ?? pool.popLast() ?? TimelineClip()
                // A long clip can fill the exact same slice at a new pinch scale
                // while fades and keys move within it.
                if view.superview != nil && view.frame == frame && zoomStart == nil,
                   !refreshing || !changedMedia.contains(clip.mediaID) { continue }
                if view.superview == nil {
                    visible[clip.id] = view
                    scroll.insertSubview(view, belowSubview: ghost)
                    if row.acceptsIncomingTransition(at: clipIndex) {
                        let button = cutButton(clip, name: item.name, audio: row.kind == .audio)
                        cuts[clip.id] = button
                        scroll.addSubview(button)
                    }
                    view.removeTarget(nil, action: nil, for: .touchUpInside)
                    view.addTarget(self, action: #selector(selectClip(_:event:)), for: .touchUpInside)
                }
                view.frame = frame
                view.showFades(clip, scale: scale, left: start)
                view.showTransitions(windows[clip.id] ?? [], scale: scale, left: start)
                view.grouped = clip.groupID.map(activeGroups.contains) ?? false
                view.showKeyframes(clip, scale: scale, left: start, selected: selectedIDs.contains(clip.id))
                if zoomStart == nil {
                    let slice = TimelineMediaSlice(clip: clip, left: start, right: end, scale: scale,
                                                   transitions: windows[clip.id] ?? [], mediaLength: item.duration)
                    view.display(clip, item: item, track: row, model: model, slice: slice,
                                 hasSound: sound.playsOwnSound(clip, on: row.kind, item: item))
                }
            }
        }
        if refreshing { changedMedia.removeAll() }
        recycle(stale, pinching: zoomStart != nil)
        // The end of a pinch invalidates this cache before filling new slots.
        clipWindow = window
    }

    private func cutButton(_ clip: Clip, name: String, audio: Bool) -> UIButton {
        let button = UIButton(type: .system)
        button.isHidden = true
        let id = clip.id
        let current = clip.transitionIn
        button.setImage(UIImage(systemName: current == nil ? "plus.circle.fill" : "arrow.left.arrow.right.circle.fill"), for: .normal)
        button.tintColor = current == nil ? .white : .systemOrange
        button.layer.shadowOpacity = 0.85
        button.layer.shadowRadius = 2
        button.accessibilityLabel = "Transition into " + name
        button.accessibilityIdentifier = "timeline.cut.\(id)"
        if let current {
            button.accessibilityValue = (audio ? "Crossfade" : current.kind.title) + ", " + scale.rate.timecode(current.duration)
        }
        button.addAction(UIAction { [weak self] _ in
            guard let self, let model = self.model, !model.isDragging, model.canHaveTransition(id) else { return }
            model.player.pause()
            self.openCut?(id)
        }, for: .touchUpInside)
        return button
    }

    // Two 44-point transition buttons can overlap after a short split.
    // Mount order can change as clips are reused. Prefer the visible
    // button nearest the tap, then the later cut if both are centred there.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit is UIButton, hit?.superview === scroll, cuts.count > 1 else { return hit }
        let tap = scroll.convert(point, from: self)
        var best = hit
        var distance = CGFloat.infinity
        var latest = Time.zero
        for (id, button) in cuts where !button.isHidden && button.isEnabled && button.isUserInteractionEnabled &&
            button.alpha > 0.01 && button.frame.contains(tap) {
            let dx = abs(button.frame.midX - tap.x)
            guard dx <= distance, let time = visible[id]?.cutTime, dx < distance || time > latest else { continue }
            best = button
            distance = dx
            latest = time
        }
        return best
    }

    private func positionCuts() {
        guard !cuts.isEmpty else { return }
        let bounds = scroll.bounds
        let enabled = tool == .select && !extendingSelection && zoomStart == nil
        let incoming = fadeIn.isHidden ? nil : scroll.convert(fadeIn.frame, from: self)
        let outgoing = fadeOut.isHidden ? nil : scroll.convert(fadeOut.frame, from: self)
        if cutWindow?.covers(bounds, fadeIn: incoming, fadeOut: outgoing, enabled: enabled) == true { return }
        var window = TimelineCutWindow(bounds: bounds, fadeIn: incoming, fadeOut: outgoing, enabled: enabled)
        guard enabled else {
            for button in cuts.values where !button.isHidden { button.isHidden = true }
            cutWindow = window
            return
        }
        for (id, button) in cuts {
            guard let view = visible[id] else { continue }
            // A long clip's cached view may start many screens after its actual cut.
            let x = bounds.width / 2 + scale.x(view.cutTime)
            var rect = CGRect(x: x - 22, y: view.frame.minY, width: 44, height: 44)
            if let incoming, rect.intersects(incoming) { rect.origin.x = incoming.minX - 44 }
            if let outgoing, rect.intersects(outgoing) { rect.origin.x = outgoing.maxX }
            if button.frame != rect { button.frame = rect }
            let hidden = !bounds.intersects(rect)
            if button.isHidden != hidden { button.isHidden = hidden }
            window.include(rect)
        }
        cutWindow = window
    }

    // The clock moves the handles, but only an edit, selection or tool change
    // affects what VoiceOver should read. Avoid formatting timecodes on each tick.
    private func updateHandleLabels(rate: FrameRate) {
        guard let clip = handleClip else { return }
        if tool.usesBody {
            bodyHandle.accessibilityIdentifier = "timeline.bodyTrim"
            bodyHandle.accessibilityLabel = "\(tool.rawValue) clip"
            bodyHandle.accessibilityHint = tool.instruction
            bodyHandle.accessibilityValue = rate.timecode(tool == .slip ? clip.sourceStart : clip.start)
            return
        }
        if tool == .select {
            fadeIn.accessibilityValue = rate.timecode(clip.fadeIn)
            fadeOut.accessibilityValue = rate.timecode(clip.fadeOut)
        }
        for handle in [startHandle, endHandle] {
            let start = handle === startHandle
            let edge = start ? "start" : "end"
            handle.accessibilityLabel = tool == .select ? "Trim \(edge)" : "\(tool.rawValue) \(edge)"
            handle.accessibilityHint = tool.instruction
            handle.accessibilityValue = tool == .ripple ? "Duration " + rate.timecode(clip.duration)
                : rate.timecode(start ? clip.start : clip.end)
        }
    }

    private func positionHandles() {
        // A scroll tick must not hide the view owning an in-flight pan.
        // Its markings are suppressed while the preview follows the finger.
        let held = gesture == nil ? nil : activeRecognizer?.view
        var showBody = held === bodyHandle, showStart = held === startHandle, showEnd = held === endHandle
        var showIncoming = false, showOutgoing = false
        defer {
            if bodyHandle.isHidden == showBody { bodyHandle.isHidden = !showBody }
            if startHandle.isHidden == showStart { startHandle.isHidden = !showStart }
            if endHandle.isHidden == showEnd { endHandle.isHidden = !showEnd }
            if fadeIn.isHidden == showIncoming { fadeIn.isHidden = !showIncoming }
            if fadeOut.isHidden == showOutgoing { fadeOut.isHidden = !showOutgoing }
            positionCuts()
        }
        guard gesture == nil, fading == nil, !scrubbing, zoomStart == nil,
              let clip = handleClip, clip.id == model?.selection,
              let view = visible[clip.id], view.isEnabled else { return }
        // A transition or 44 pt grip can cover an entire short clip. While
        // extending a selection leave both sides of the cut available for
        // a tap or hold. Explicit trim tools keep their own controls.
        guard !copyOnDrag, !extendingSelection || tool != .select else { return }
        if tool.usesBody {
            let frame = scroll.convert(view.frame, to: self).intersection(scroll.frame)
            guard !frame.isNull, frame.height >= 44, scroll.frame.width >= 44 else { return }
            bodyHandle.center = CGPoint(x: min(max(frame.midX, scroll.frame.minX + 22), scroll.frame.maxX - 22),
                                        y: frame.midY)
            showBody = true
            return
        }
        let left = scroll.frame.midX + scale.x(clip.start) - scroll.contentOffset.x
        let right = scroll.frame.midX + scale.x(clip.end) - scroll.contentOffset.x
        let rowCenter = scroll.convert(view.center, to: self).y
        guard let layout = TimelineHandleLayout(viewport: scroll.frame, rowCenter: rowCenter, fades: tool == .select)
        else { return }
        let body = tool == .select ? layout.bodyCenter(left: left, right: right) : nil
        if let top = layout.fadeTop {
            let fades = layout.centers(left + scale.x(clip.fadeIn), right - scale.x(clip.fadeOut), clearing: body)
            if let x = fades.left {
                fadeIn.center = CGPoint(x: x, y: top + 22)
                showIncoming = true
            }
            if let x = fades.right {
                fadeOut.center = CGPoint(x: x, y: top + 22)
                showOutgoing = true
            }
        }
        let trims = layout.centers(left, right, clearing: body)
        for (handle, center, edge) in [(startHandle, trims.left, left), (endHandle, trims.right, right)] {
            guard let x = center else { continue }
            handle.center = CGPoint(x: x, y: layout.trimTop + 22)
            let height = min(42, max(10, rowCenter + rowHeight / 2 - 3 - layout.trimTop))
            let barX = min(max(edge - x + 18, 0), 36)
            if let bar = handle.subviews.first as? TimelineTrimBar {
                bar.frame = CGRect(x: barX, y: 0, width: 8, height: height)
                bar.showCut(at: edge - x + 22 - barX)
            }
            if handle === startHandle { showStart = true } else { showEnd = true }
        }
    }

    private func makeFadeHandle(_ incoming: Bool) -> UIView {
        let handle = UIView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        let icon = UIImageView(image: UIImage(systemName: incoming ? "arrow.up.right.circle.fill" : "arrow.down.right.circle.fill"))
        icon.frame = CGRect(x: 12, y: 12, width: 20, height: 20)
        icon.backgroundColor = .black
        icon.layer.cornerRadius = 10
        icon.tintColor = .systemMint
        handle.addSubview(icon)
        handle.isAccessibilityElement = true
        handle.accessibilityIdentifier = incoming ? "timeline.fadeIn" : "timeline.fadeOut"
        handle.accessibilityLabel = incoming ? "Fade in" : "Fade out"
        handle.accessibilityHint = "Drag horizontally or adjust in Effect Controls."
        installHandlePan(on: handle, action: #selector(fadeGesture(_:)))
        return handle
    }

    @objc private func fadeGesture(_ pan: UIPanGestureRecognizer) {
        guard let model else { return }
        switch pan.state {
        case .began:
            guard gesture == nil, fading == nil, !scrubbing, zoomStart == nil, !model.isDragging,
                  model.isOpen, let clip = model.selectedClip, visible[clip.id]?.isEnabled == true else { return }
            model.player.pause()
            fading = (clip, pan.view === fadeIn)
            activeRecognizer = pan
            editSession = TimelineDragSession(model)
            fallthrough
        case .changed, .ended:
            guard activeRecognizer === pan, let (clip, incoming) = fading else { return }
            guard editSession?.accepts(model) == true, model.selection == clip.id else { finishFade(cancel: true); return }
            let delta = scale.rate.snap(Time(seconds: Double(pan.translation(in: self).x / scale.pointsPerSecond)))
            model.adjustSelection("Fade") {
                if incoming {
                    $0.fadeIn = (clip.fadeIn + delta).clamped(.zero, clip.duration - clip.fadeOut)
                } else {
                    $0.fadeOut = (clip.fadeOut - delta).clamped(.zero, clip.duration - clip.fadeIn)
                }
            }
            if pan.state == .ended {
                finishFade(cancel: false)
            } else if let current = model.selectedClip, let view = visible[clip.id] {
                view.showFades(current, scale: scale, left: view.frame.minX - scroll.bounds.width / 2)
                let length = incoming ? current.fadeIn : current.fadeOut
                let time = incoming ? current.start + length : current.end - length
                let x = scroll.frame.midX + scale.x(time) - scroll.contentOffset.x
                pan.view?.center.x = min(max(x, scroll.frame.minX + 22), scroll.frame.maxX - 22)
            }
        case .failed, .cancelled:
            if activeRecognizer === pan { finishFade(cancel: true) }
        default: break
        }
    }

    private func finishFade(cancel: Bool) {
        guard fading != nil else { return }
        fading = nil
        activeRecognizer = nil
        editSession?.finish(model, action: cancel ? nil : "Fade")
        editSession = nil
        project = nil
        if let model { update(model) }
    }

    private func makeHandle(_ start: Bool, body: Bool = false) -> UIView {
        let handle = UIView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        if body {
            let icon = UIImageView(image: UIImage(systemName: "arrow.left.and.right.circle.fill"))
            icon.frame = handle.bounds.insetBy(dx: 4, dy: 4)
            icon.backgroundColor = .black
            icon.layer.cornerRadius = 18
            icon.tintColor = .systemYellow
            handle.addSubview(icon)
        } else {
            let bar = TimelineTrimBar(frame: CGRect(x: 16, y: 0, width: 12, height: 44))
            handle.addSubview(bar)
        }
        handle.accessibilityIdentifier = start ? "timeline.trimStart" : "timeline.trimEnd"
        handle.accessibilityLabel = start ? "Trim start" : "Trim end"
        handle.isAccessibilityElement = true
        handle.accessibilityCustomActions = [-1, 1].map { frames in
            UIAccessibilityCustomAction(name: frames < 0 ? "One frame earlier" : "One frame later") { [weak self] _ in
                guard let self, let model = self.model, !model.isDragging, let clip = model.selectedClip else { return false }
                let delta = model.project.settings.frameRate.time(ofFrame: Int64(frames))
                model.player.pause()
                switch self.tool {
                case .splitEdit:
                    return model.edit("Split edit") {
                        try TimelineDrag.trimOneEdge(in: &$0, clip: clip, start: start,
                                                     to: (start ? clip.start : clip.end) + delta)
                    }
                case .slip: return model.slip(clip.id, by: delta)
                case .slide: return model.slide(clip.id, by: delta)
                case .ripple:
                    return start ? model.rippleTrimStart(clip.id, to: clip.start + delta)
                        : model.rippleTrimEnd(clip.id, to: clip.end + delta)
                case .roll:
                    guard let drag = self.drag(start ? .start : .end, id: clip.id, origin: .zero),
                          let left = drag.rollLeft else { return false }
                    return model.rollEdit(left, to: (start ? clip.start : clip.end) + delta)
                case .select: break
                }
                return model.edit(start ? "Trim start" : "Trim end") {
                    if start { try $0.trimGroupStart(clip.id, to: clip.start + delta) }
                    else { try $0.trimGroupEnd(clip.id, to: clip.end + delta) }
                }
            }
        }
        installHandlePan(on: handle, action: #selector(editGesture(_:)), edge: !body)
        return handle
    }

    private func installHandlePan(on handle: UIView, action: Selector, edge: Bool = true) {
        let pan = UIPanGestureRecognizer(target: self, action: action)
        handle.addGestureRecognizer(pan)
        guard edge else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapCoveredClip(_:)))
        tap.require(toFail: pan)
        handle.addGestureRecognizer(tap)
    }

    // A one-frame tail after a split can sit entirely under the previous clip's
    // fade and trim controls. A tap can reach it without giving up either pan.
    @objc private func tapCoveredClip(_ tap: UITapGestureRecognizer) {
        guard let handle = tap.view, !handle.isHidden, tool == .select, !extendingSelection, !copyOnDrag,
              !scrubbing, zoomStart == nil, gesture == nil, fading == nil,
              let model, model.isOpen, !model.isDragging, project == model.project,
              let selected = handleClip, selected.id == model.selection,
              let source = visible[selected.id] else { return }
        let point = tap.location(in: scroll)
        let row = Int(floor(point.y / rowHeight))
        // Handles may be shifted up or down to stay on screen. Never reach into another lane.
        guard rows.indices.contains(row), source.frame.minY <= point.y, point.y < source.frame.maxY else { return }
        let grip = scroll.convert(handle.bounds, from: handle)
        let padding = scroll.bounds.width / 2
        let start = handle === startHandle || handle === fadeIn
        guard grip.contains(point),
              let clip = scale.coveredClip(in: rows[row].clips, at: point.x - padding,
                                           under: (grip.minX - padding)..<(grip.maxX - padding),
                                           beside: selected, start: start),
              let target = visible[clip.id], target.isEnabled, !target.isHidden else { return }
        activateClip(target, event: nil, tapped: true)
    }

    private func drag(_ mode: TimelineDrag.Mode, id: UUID, origin: CGPoint) -> TimelineDrag? {
        guard let model else { return nil }
        let result = TimelineDrag(mode: mode, id: id, origin: origin, project: model.project,
                                  scale: scale, playhead: model.player.time, tool: tool)
        if result == nil && tool == .roll { model.message = "Roll needs two clips that touch." }
        return result
    }

    @objc private func editGesture(_ sender: UIGestureRecognizer) {
        guard let model else { return }
        if let press = sender as? UILongPressGestureRecognizer, handleMarquee(press, model: model) { return }
        let point = sender.location(in: self)
        switch sender.state {
        case .began:
            guard gesture == nil, fading == nil, !scrubbing, zoomStart == nil,
                  !model.isDragging, model.isOpen else { return }
            let mode: TimelineDrag.Mode
            let id: UUID?
            if let pan = sender as? UIPanGestureRecognizer {
                mode = tool.usesBody ? .move : (pan.view === startHandle ? .start : .end)
                id = model.selection
            } else {
                let location = sender.location(in: scroll)
                let hit = scroll.hitTest(location, with: nil)
                guard let entry = visible.first(where: { $0.value === hit }), entry.value.isEnabled else { return }
                id = entry.key
                mode = tool.usesBody || tool == .select ? .move : (location.x < entry.value.frame.midX ? .start : .end)
            }
            guard let id else { return }
            let offset = (sender as? UIPanGestureRecognizer)?.translation(in: self) ?? .zero
            let origin = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
            guard let drag = drag(mode, id: id, origin: origin) else { return }
            model.player.pause()
            gesture = drag
            activeRecognizer = sender
            // Reuse the ordered link/group expansion already calculated for
            // selection highlights, unless a model change beat this UI update.
            let current = selection == model.selection && explicitSelection == model.selectedClipIDs &&
                project == model.project
            let selected = current ? orderedSelection : model.selectedIDs
            if sender === optionPress || copyOnDrag {
                let ids = drag.members(in: model.project, selected: selected)
                guard !model.isImporting, !model.isRecordingVoiceOver, !model.exporter.isExporting,
                      let copy = TimelinePlacement(drag: drag, ids: ids, rows: rows, copying: true) else {
                    gesture = nil
                    activeRecognizer = nil
                    return
                }
                placement = copy
                let points = model.snapPoints(ignoring: nil, extra: [scale.rate.snap(model.player.time)])
                gesture?.prepareCopy(snappingTo: points)
                beginEdit(drag, model: model)
                positionHandles()
                UISelectionFeedbackGenerator().selectionChanged()
                updateEdit(at: point, ending: false, model: model)
                return
            }
            // Grabbing a linked or grouped partner must preserve the rest of the selection.
            if selected.contains(id) { model.selectedClipIDs.insert(id) }
            model.selection = id
            selectedIDs = gesture?.prepare(in: model.project, selected: selected, playhead: model.player.time,
                                           beats: model.snapToBeats) ?? []
            if mode == .move, tool == .select, selectedIDs.count > 1 {
                guard let move = TimelinePlacement(drag: drag, ids: Array(selectedIDs), rows: rows, copying: false) else {
                    gesture = nil
                    activeRecognizer = nil
                    return
                }
                guard !move.sourceLocked else {
                    gesture = nil
                    activeRecognizer = nil
                    model.message = "Unlock all selected tracks before moving these clips."
                    return
                }
                placement = move
            }
            for (id, clip) in visible { clip.isSelected = selectedIDs.contains(id) }
            beginEdit(drag, model: model)
            if placement != nil {
                positionHandles()
                UISelectionFeedbackGenerator().selectionChanged()
                updateEdit(at: point, ending: false, model: model)
                return
            }
            if mode == .move { UISelectionFeedbackGenerator().selectionChanged() }
            fallthrough
        case .changed, .ended:
            guard activeRecognizer === sender else { return }
            if sender.state == .changed {
                edgeScroll?.aim(at: point)
                updateEdgeLink()
            }
            updateEdit(at: point, ending: sender.state == .ended, model: model)
        case .cancelled, .failed:
            if activeRecognizer === sender { finishEdit(cancel: true) }
        default: break
        }
    }

    private func beginEdit(_ drag: TimelineDrag, model: EditorModel) {
        if let pan = activeRecognizer as? UIPanGestureRecognizer { pan.view?.layer.opacity = 0 }
        if drag.tool != .slip {
            edgeScroll = TimelineEdgeScroll(viewport: scroll.frame, content: scroll.contentSize,
                                            offset: scroll.contentOffset, grab: drag.origin,
                                            allowsRows: drag.mode == .move && drag.tool == .select)
        }
        editSession = TimelineDragSession(model)
    }

    private func stopEdgeLink() {
        edgeLink?.invalidate()
        edgeLink = nil
        lastEdgeTick = nil
    }

    private func updateEdgeLink() {
        guard edgeScroll?.moving == true else { stopEdgeLink(); return }
        guard edgeLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(scrollEdit(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        edgeLink = link
    }

    @objc private func scrollEdit(_ link: CADisplayLink) {
        guard link === edgeLink else { return }
        guard let model, model.isOpen, editSession?.accepts(model) == true,
              window?.windowScene?.activationState == .foregroundActive,
              activeRecognizer?.state == .changed, var edge = edgeScroll,
              edge.viewport == scroll.frame else { finishEdit(cancel: true); return }
        edge.advance(seconds: link.targetTimestamp - (lastEdgeTick ?? link.timestamp))
        lastEdgeTick = link.targetTimestamp
        edgeScroll = edge
        let before = scroll.contentOffset
        scroll.contentOffset = edge.offset
        if scroll.contentOffset != before {
            updateEdit(at: edge.finger, ending: false, model: model, scrolled: true)
        }
        if !edge.moving { stopEdgeLink() }
    }

    private func updateEdit(at point: CGPoint, ending: Bool, model: EditorModel, scrolled: Bool = false) {
        guard let drag = gesture else { return }
        guard editSession?.accepts(model) == true, model.isOpen,
              edgeScroll == nil || edgeScroll?.viewport == scroll.frame else { finishEdit(cancel: true); return }
        let x = edgeScroll?.dragX(at: point.x, displayed: scroll.contentOffset) ?? point.x
        let row = Int(floor((point.y - scroll.frame.minY + scroll.contentOffset.y) / rowHeight))
        if let placement {
            let drop = placement.landing(drag: drag, x: x, row: row, rows: rows)
            updatePlacement(placement, drop: drop, point: point, anchor: drag.clip.id, ending: ending, model: model)
            return
        }
        guard model.selection == drag.clip.id else { finishEdit(cancel: true); return }
        let destination = rows.indices.contains(row) ? rows[row] : nil
        let preview = drag.preview(at: x, destination: destination)
        // Always revalidate the final release, even at an unchanged coordinate.
        if !ending, lastEditPreview == preview {
            if scrolled { previewSelection(in: model.project, valid: lastEditApplied) }
            return
        }
        lastEditPreview = preview
        var failure: Error?
        let applied = preview.valid && model.proEdit(drag.name) { project in
            do { try drag.apply(to: &project, track: preview.track, time: preview.time) }
            catch { failure = error; throw error }
        }
        lastEditApplied = applied
        if ending {
            finishEdit(cancel: !applied)
            if tool != .select, let failure { model.message = EditorModel.describe(failure) }
        } else {
            previewSelection(in: model.project, valid: applied)
            if tool != .select, let clip = model.selectedClip {
                trimReadout.show(clip, drag: drag, model: model, valid: applied)
            }
        }
    }

    private func updatePlacement(_ placement: TimelinePlacement, drop: TimelinePlacement.Landing,
                                 point: CGPoint, anchor: UUID, ending: Bool, model: EditorModel) {
        let valid = scroll.frame.contains(point) && drop.valid
        if ending {
            // Validate against the same snapshot used for the ghosts. Never let a stale
            // selection or a collision send the clips to a different free gap.
            guard valid, project == model.project, !model.isImporting, !model.isRecordingVoiceOver,
                  !model.exporter.isExporting else { finishEdit(cancel: true); return }
            let placed: Bool
            if placement.copying {
                placed = model.duplicateClips(placement.ids, to: drop.start, videoTracks: drop.videoTracks,
                                              audioTracks: drop.audioTracks, mode: .nearestFree)
            } else {
                let changed = drop.delta != .zero || drop.videoTracks != 0 || drop.audioTracks != 0
                placed = changed && model.selection == anchor && Set(model.selectedIDs) == selectedIDs &&
                    model.moveSelection(by: drop.delta, videoTracks: drop.videoTracks, audioTracks: drop.audioTracks)
            }
            finishEdit(cancel: !placed)
        } else {
            guard let project else { finishEdit(cancel: true); return }
            // Jitter inside one snapped frame leaves the preview in place.
            // An edge scroll or crossing the viewport still needs a redraw.
            let preview = TimelinePlacement.Preview(drop: drop, valid: valid, bounds: scroll.bounds,
                                                    pointsPerSecond: scale.pointsPerSecond, rowHeight: rowHeight)
            guard preview != placementPreview else { return }
            placementPreview = preview
            previewSelection(in: project, valid: valid, landing: drop)
            trimReadout.showPlacement(valid ? scale.rate.timecode(drop.start) : nil, copying: placement.copying)
        }
    }

    // Read every member back after the edit, including partners on different tracks.
    private func previewSelection(in project: Project, valid: Bool, landing: TimelinePlacement.Landing? = nil) {
        ghost.frame = scroll.bounds
        ghost.bounds = scroll.bounds
        ghost.isHidden = false
        scroll.bringSubviewToFront(ghost)
        let bars = ghost.subviews
        let tint: UIColor = placement?.copying == true ? .systemMint : .systemYellow
        let primary = (valid ? tint : UIColor.systemRed).withAlphaComponent(0.55)
        var index = 0
        defer { for bar in bars.dropFirst(index) where !bar.isHidden { bar.isHidden = true } }
        func draw(_ range: TimeRange, row: Int, tint: UIColor) {
            let span = CGRect(x: scroll.bounds.width / 2 + scale.x(range.start),
                              y: CGFloat(row) * rowHeight + 2,
                              width: max(1, scale.x(range.duration)), height: rowHeight - 4)
            let preview = span.intersection(scroll.bounds)
            guard !preview.isNull else { return }
            let bar: UIView
            if index < bars.count {
                bar = bars[index]
            } else {
                bar = UIView()
                bar.layer.cornerRadius = 4
                ghost.addSubview(bar)
            }
            if bar.frame != preview { bar.frame = preview }
            if bar.backgroundColor != tint { bar.backgroundColor = tint }
            if bar.isHidden { bar.isHidden = false }
            index += 1
        }
        if let landing, let placement {
            if !placement.copying {
                for (id, view) in visible where selectedIDs.contains(id) { view.alpha = 0.25 }
            }
            placement.preview(landing, in: scroll.bounds, scale: scale, rowHeight: rowHeight) { range, row in
                draw(range, row: row, tint: primary)
            }
            return
        }
        func highlight(_ clip: Clip, row: Int, tint: UIColor) {
            visible[clip.id]?.alpha = 0.25
            draw(clip.range, row: row, tint: tint)
        }
        // The selection may cover the whole project. Draw only the moving clips in this viewport.
        let left = scroll.bounds.minX - scroll.bounds.width / 2
        let window = left..<(left + scroll.bounds.width)
        for (id, view) in visible where selectedIDs.contains(id) { view.alpha = 0.25 }
        for (row, old) in rows.enumerated() {
            let y = CGFloat(row) * rowHeight
            guard y + rowHeight > scroll.bounds.minY, y < scroll.bounds.maxY,
                  let track = project.track(old.id) else { continue }
            for clip in scale.visible(track.clips, in: window) where selectedIDs.contains(clip.id) {
                highlight(clip, row: row, tint: primary)
            }
        }
        // Pro trims keep track order and clip IDs. Show moving neighbours in blue.
        guard tool == .roll || tool == .slide || tool == .ripple else { return }
        let neighbour = UIColor.systemBlue.withAlphaComponent(0.55)
        for (row, old) in rows.enumerated() {
            let y = CGFloat(row) * rowHeight
            guard y + rowHeight > scroll.bounds.minY, y < scroll.bounds.maxY,
                  let track = project.track(old.id) else { continue }
            let before = scale.visible(old.clips, in: window).indices
            let after = scale.visible(track.clips, in: window).indices
            for i in Set(before).union(after) where old.clips.indices.contains(i) && track.clips.indices.contains(i) {
                let clip = track.clips[i]
                guard !selectedIDs.contains(clip.id) else { continue }
                if clip.start != old.clips[i].start || clip.end != old.clips[i].end {
                    highlight(clip, row: row, tint: neighbour)
                } else {
                    visible[clip.id]?.alpha = old.hidden || old.locked ? 0.55 : 1
                }
            }
        }
    }

    private func finishEdit(cancel: Bool) {
        stopEdgeLink()
        guard let drag = gesture else { return }
        let start = edgeScroll?.start
        edgeScroll = nil
        let offset = scroll.contentOffset
        lastEditPreview = nil
        gesture = nil
        if let pan = activeRecognizer as? UIPanGestureRecognizer { pan.view?.layer.opacity = 1 }
        activeRecognizer = nil
        ghost.isHidden = true
        trimReadout.hide()
        let name = placement.map { $0.copying ? "Duplicate" : "Move clips" } ?? drag.name
        placement = nil
        placementPreview = nil
        let committed = editSession?.finish(model, action: cancel ? nil : name) == true
        editSession = nil
        if let start, offset != start {
            if !committed {
                scroll.contentOffset = start
            } else if start.x != offset.x {
                model?.editorSeek(scale.time(offset.x))
            }
        }
        project = nil
        if let model { update(model) }
    }

    // An edge link can already be idle at a limit. Do not depend on its next
    // tick (or on a final touch callback) to retire the edit on an interruption.
    @objc private func sceneDeactivating(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene, scene === window?.windowScene else { return }
        if zoom?.surface === self { zoom?.projectDrag = nil }
        cancelTimelineTouches()
    }

    private func cancelTimelineTouches() {
        clearMediaHover()
        clearEffectHover()
        finishFade(cancel: true)
        finishEdit(cancel: true)
        dismissMarquee()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            dropGuide.removeFromSuperview()
            cancelTimelineTouches()
        } else {
            // The first size proposal can arrive offscreen, before queued
            // zoom commands are allowed to use this surface.
            setNeedsLayout()
        }
        super.willMove(toWindow: newWindow)
    }

    @objc private func selectClip(_ sender: TimelineClip, event: UIEvent?) {
        activateClip(sender, event: event, tapped: event?.touches(for: sender)?.isEmpty == false)
    }

    private func activateClip(_ sender: TimelineClip, event: UIEvent?, tapped: Bool) {
        guard let model, !model.isDragging, let id = visible.first(where: { $0.value === sender })?.key else { return }
        // A finger, Pencil or pointer tap returns typing focus to this sequence.
        // Keyboard and accessibility activation must not dismiss an active field.
        if tapped, let window,
           window.rootViewController?.presentedViewController == nil {
            switch EditorTextFocus.leaveField(in: window) {
            case .idle: break
            case .blocked: return
            case .ended:
                guard !model.isDragging, visible[id] === sender, model.project.clip(id) != nil else { return }
            }
        }
        let modifiers = event?.modifierFlags ?? []
        let extend = extendingSelection || modifiers.contains(.shift) || modifiers.contains(.command)
        if !extend, event?.touches(for: sender)?.first?.tapCount == 2,
           model.isOpen, !model.isImporting, !model.isRecordingVoiceOver, !model.exporter.isExporting,
           model.isCompoundClip(id) {
            model.player.pause()
            model.openSequence(id)
            return
        }
        let clear = !extend && model.selection == id && model.selectedClipIDs.count <= 1
        model.select(clear ? nil : id, extending: extend)
    }

    // Reuse the timeline's long press. Ordinary swipes still scrub and a press on a clip still moves it.
    private func handleMarquee(_ press: UILongPressGestureRecognizer, model: EditorModel) -> Bool {
        let point = press.location(in: scroll)
        if press.state == .began {
            guard extendingSelection, model.isOpen, !model.isDragging, zoomStart == nil,
                  scroll.hitTest(point, with: nil) === scroll else { return false }
            model.player.pause()
            marqueeStart = point
            marquee.isUserInteractionEnabled = false
            marquee.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.18)
            marquee.layer.borderColor = UIColor.systemBlue.cgColor
            marquee.layer.borderWidth = 1.5
            scroll.addSubview(marquee)
            UISelectionFeedbackGenerator().selectionChanged()
        }
        guard let start = marqueeStart else { return false }
        let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                          width: max(1, abs(start.x - point.x)), height: max(1, abs(start.y - point.y)))
        marquee.frame = rect.intersection(scroll.bounds)
        switch press.state {
        case .ended:
            // Commit only on release. Sorting makes the top-left hit the inspector's primary clip.
            let hits = visible.filter { $0.value.isEnabled && $0.value.frame.intersects(marquee.frame) }
                .sorted { ($0.value.frame.minY, $0.value.frame.minX) < ($1.value.frame.minY, $1.value.frame.minX) }
            dismissMarquee()
            model.select(hits.map(\.key))
        case .failed, .cancelled: dismissMarquee()
        default: break
        }
        return true
    }

    private func dismissMarquee() {
        marqueeStart = nil
        marquee.removeFromSuperview()
    }
}

// The bracket ends on the true cut when a short clip's grip sits outside it.
// Noninteractive guides never enlarge the grip's 44-point touch target.
private final class TimelineTrimBar: UIView {
    private let line = UIView()
    private let tip = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 4
        backgroundColor = .systemYellow
        line.backgroundColor = .systemYellow
        tip.backgroundColor = .systemYellow
        addSubview(line)
        addSubview(tip)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showCut(at cut: CGFloat) {
        let displaced = cut < 0 || cut > bounds.width
        let span = displaced ? CGRect(x: min(cut, bounds.midX), y: 0, width: abs(cut - bounds.midX), height: 2) : .zero
        let mark = displaced ? CGRect(x: cut - 1, y: 0, width: 2, height: min(10, bounds.height)) : .zero
        if line.frame != span { line.frame = span }
        if tip.frame != mark { tip.frame = mark }
    }
}

// Short clips keep their true duration. In the surrounding gap, prefer the nearest clip.
private final class TimelineScroll: UIScrollView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit === self || hit is TimelineClip else { return hit }
        // A one-point minimum width can overlap the next clip. Prefer the latest real start.
        var exact: TimelineClip?
        for case let clip as TimelineClip in subviews where clip.isEnabled && !clip.isHidden && clip.frame.contains(point) {
            if clip.frame.minX > (exact?.frame.minX ?? -.infinity) { exact = clip }
        }
        if let exact { return exact }
        let clips = subviews.compactMap { $0 as? TimelineClip }.filter { $0.isEnabled && !$0.isHidden }
        let nearby = clips.filter { $0.point(inside: convert(point, to: $0), with: event) }
        // Keep the earlier clip when a tap in a gap is exactly halfway.
        return nearby.min {
            (abs($0.frame.midX - point.x), $0.frame.midX) < (abs($1.frame.midX - point.x), $1.frame.midX)
        } ?? hit
    }
}

extension TimelineSurface: UIGestureRecognizerDelegate {
    // Capture Option at touch-down. Releasing it halfway through must never move the originals.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        tool == .select && event.modifierFlags.contains(.alternate)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.view is TimelineClip
    }
}

private final class TimelineRuler: UIView {
    private let ticks = TimelineTickLabels()
    private var drawn: TimelineTickWindow?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        ticks.isUserInteractionEnabled = false
        ticks.isOpaque = false
        addSubview(ticks)
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func update(_ scale: TimelineScale, left: CGFloat) {
        if let drawn, drawn.covers(scale: scale, left: left, width: bounds.width) {
            ticks.frame.origin.x = drawn.origin - left
            return
        }
        let window = TimelineTickWindow(scale: scale, left: left, width: bounds.width)
        drawn = window
        ticks.frame = CGRect(x: window.origin - left, y: 0, width: window.width, height: 26)
        ticks.update(scale, left: window.origin)
    }
}

private final class TimelineTickLabels: UIView {
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var left: CGFloat = 0

    func update(_ scale: TimelineScale, left: CGFloat) {
        self.scale = scale
        self.left = left
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: UIColor(Studio.muted)
        ]
        let strong = UIColor(Studio.muted)
        let subtle = strong.withAlphaComponent(0.55)
        TimelineTickPlan(scale).draw(scale: scale, left: left, width: bounds.width) { x, height, label in
            if let label {
                (label as NSString).draw(at: CGPoint(x: x + 3, y: 2), withAttributes: attributes)
            }
            (height == 3 ? subtle : strong).setFill()
            UIRectFill(CGRect(x: x, y: 25 - height, width: 1, height: height))
        }
    }
}

/// Keep the two-point cursor visible on sky, white and black thumbnails.
/// Its pointer sits above the marker ribbon, which starts at y = 26.
private final class TimelinePlayhead: UIView {
    override func draw(_ rect: CGRect) {
        let x = bounds.midX
        let contrast = UIColor(Studio.canvas)
        contrast.setFill()
        UIRectFill(CGRect(x: x - 2, y: 20, width: 4, height: max(0, bounds.height - 20)))
        UIColor(Studio.sky).setFill()
        UIRectFill(CGRect(x: x - 1, y: 20, width: 2, height: max(0, bounds.height - 20)))
        let pointer = UIBezierPath()
        pointer.move(to: CGPoint(x: x - 5, y: 17))
        pointer.addLine(to: CGPoint(x: x + 5, y: 17))
        pointer.addLine(to: CGPoint(x: x + 5, y: 20))
        pointer.addLine(to: CGPoint(x: x, y: 25))
        pointer.addLine(to: CGPoint(x: x - 5, y: 20))
        pointer.close()
        pointer.fill()
        contrast.setStroke()
        pointer.stroke()
    }
}

extension TimelineSurface: UIDropInteractionDelegate {
    private func localPhotos(_ session: UIDropSession) -> Bool {
        session.localDragSession != nil && session.hasItemsConforming(toTypeIdentifiers: [GalleryTransfer.type])
    }

    private func hasProjectItems(_ session: UIDropSession) -> Bool {
        session.items.contains { $0.itemProvider.registeredTypeIdentifiers.contains(where: ProjectItemTransfer.isProjectType) }
    }

    private func projectDrag(_ session: UIDropSession) -> ProjectItemTransfer.Drag? {
        guard let model, let zoom, zoom.surface === self, let drag = zoom.projectDrag, drag.owner === model,
              session.localDragSession != nil, session.items.count == 1,
              let provider = session.items.first?.itemProvider,
              ProjectItemTransfer.kind(types: provider.registeredTypeIdentifiers, session: drag.token) == drag.plan.kind
        else { return nil }
        return drag
    }

    private func clearMediaHover() {
        guard mediaHover != nil else { return }
        mediaHover = nil
        dropCount = 0
        dropGuide.removeFromSuperview()
    }

    private func landing(_ drag: ProjectItemTransfer.Drag, at point: CGPoint) -> TimelineMediaDrop.Landing? {
        guard let model, drag.owner === model, zoom?.surface === self, ProjectItemTransfer.ready(model), zoomStart == nil,
              drag.source.path == model.timelinePath, let target = destination(point) else { return nil }
        return drag.plan.landing(at: target.time, track: target.row.map { rows[$0].id })
    }

    private func updateMediaHover(at point: CGPoint) {
        mediaHover?.point = point
        guard let drag = zoom?.projectDrag, drag.token == mediaHover?.token,
              let landing = landing(drag, at: point), let row = rows.firstIndex(where: { $0.id == landing.track }) else {
            mediaHover?.landing = nil
            dropGuide.removeFromSuperview()
            return
        }
        mediaHover?.landing = landing
        let target = TimelineDropTarget(landing: landing, duration: drag.plan.duration, row: row,
                                        viewport: scroll.frame, offset: scroll.contentOffset,
                                        rowHeight: rowHeight, scale: scale)
        if dropGuide.superview == nil { addSubview(dropGuide) }
        dropGuide.frame = bounds
        dropGuide.show(target, viewport: scroll.frame, rate: drag.plan.rate, automatic: false, track: rows[row].name)
    }

    private func hasEffect(_ session: UIDropSession) -> Bool {
        session.items.contains { $0.itemProvider.registeredTypeIdentifiers.contains(where: EffectDragSnapshot.isEffectType) }
    }

    private func effectType(_ session: UIDropSession) -> String? {
        guard let model, let zoom, zoom.surface === self, session.localDragSession != nil,
              session.items.count == 1, let provider = session.items.first?.itemProvider else { return nil }
        let expected = EffectDragSnapshot.type(session: zoom.mediaSession, selection: model.selection)
        return provider.registeredTypeIdentifiers == [expected] ? expected : nil
    }

    private func effectTarget(at point: CGPoint) -> TimelineEffectTarget? {
        guard let model, zoom?.surface === self, zoomStart == nil, ProjectItemTransfer.ready(model),
              let hover = effectHover, hover.selection == model.selection,
              let target = TimelineEffectTarget(point: point, viewport: scroll.frame, offset: scroll.contentOffset,
                                                rowHeight: rowHeight, rows: rows, scale: scale),
              visible[target.clip] != nil else { return nil }
        return target
    }

    // Re-evaluate under a stationary pointer if the timeline scrolls. The
    // overlay never selects a clip or invalidates the SwiftUI inspector.
    private func updateEffectHover(at point: CGPoint) {
        let target = effectTarget(at: point)
        effectHover?.point = point
        guard target != effectHover?.target else { return }
        effectHover?.target = target
        guard let target else { effectOutline.removeFromSuperview(); return }
        if effectOutline.superview == nil { addSubview(effectOutline) }
        effectOutline.frame = target.outline
    }

    private func clearEffectHover() {
        guard effectHover != nil else { return }
        effectHover = nil
        dropCount = 0
        effectOutline.removeFromSuperview()
    }

    private func dropEffect(_ session: UIDropSession) {
        defer { clearEffectHover() }
        guard let model, let zoom, let type = effectType(session), let provider = session.items.first?.itemProvider,
              let last = effectHover?.target, let target = effectTarget(at: session.location(in: self)),
              last.clip == target.clip, last.track == target.track, project == model.project else { return }
        let snapshot = EffectDragSnapshot(model)
        provider.loadDataRepresentation(forTypeIdentifier: type) { [weak self, weak model] data, _ in
            guard let data, let kind = EffectKind(rawValue: String(decoding: data, as: UTF8.self)),
                  kind != .unsupported else { return }
            Task { @MainActor in
                guard let self, let model, self.model === model, self.zoom === zoom, zoom.surface === self,
                      self.window?.windowScene?.activationState == .foregroundActive, snapshot.ready(model),
                      target.accepts(model.project) else { return }
                model.addBrowserEffect(kind, to: target.clip, group: model.selectedPictures)
            }
        }
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        if hasEffect(session) { return effectType(session) != nil }
        if hasProjectItems(session) { return projectDrag(session) != nil }
        return localPhotos(session) || session.hasItemsConforming(toTypeIdentifiers: EditorModel.pasteableTypeIdentifiers)
    }

    private func destination(_ point: CGPoint) -> TimelineDropTarget? {
        guard let model, model.isOpen, !model.isImporting, !model.isDragging, zoomStart == nil else { return nil }
        return TimelineDropTarget(point: point, viewport: scroll.frame,
                                  offset: scroll.contentOffset, rowHeight: rowHeight, rows: rows.count, scale: scale)
    }

    // Check advertised types only when entering or adding items to a drag. A link,
    // a mixed selection or a Photos selection may use more than one track.
    private func preferredKind(_ session: UIDropSession) -> TrackKind? {
        if localPhotos(session) { return .video }
        var kind: TrackKind?
        for item in session.items {
            let provider = item.itemProvider
            let audio = provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier)
            let picture = [UTType.image, .movie, .video].contains {
                provider.hasItemConformingToTypeIdentifier($0.identifier)
            }
            guard audio != picture else { return nil }
            let next: TrackKind = audio ? .audio : .video
            if let kind, kind != next { return nil }
            kind = next
        }
        return kind
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
        clearEffectHover()
        clearMediaHover()
        dropCount = 0
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        if dropCount != session.items.count {
            clearEffectHover()
            clearMediaHover()
            dropGuide.removeFromSuperview()
            if hasEffect(session) {
                guard effectType(session) != nil else { return UIDropProposal(operation: .cancel) }
                effectHover = (session.location(in: self), model?.selection, nil)
            } else if hasProjectItems(session) {
                guard let model, let drag = projectDrag(session),
                      drag.source.resolve(in: model.rootProject, path: model.timelinePath) != nil,
                      drag.matches(project, model.project) else { return UIDropProposal(operation: .cancel) }
                mediaHover = (session.location(in: self), drag.token, nil)
            } else {
                dropKind = preferredKind(session)
            }
            dropCount = session.items.count
        }
        if effectHover != nil {
            updateEffectHover(at: session.location(in: self))
            return UIDropProposal(operation: effectHover?.target == nil ? .cancel : .copy)
        }
        if mediaHover != nil {
            updateMediaHover(at: session.location(in: self))
            return UIDropProposal(operation: mediaHover?.landing == nil ? .cancel : .copy)
        }
        guard let target = destination(session.location(in: self)) else {
            dropGuide.removeFromSuperview()
            return UIDropProposal(operation: .cancel)
        }
        let track = target.row.map { rows[$0] }
        let automatic = track?.locked != false || track?.kind != dropKind
        if dropGuide.superview == nil { addSubview(dropGuide) }
        dropGuide.frame = bounds
        dropGuide.show(target, viewport: scroll.frame, rate: scale.rate, automatic: automatic)
        return UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
        clearEffectHover()
        clearMediaHover()
        dropGuide.removeFromSuperview()
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        clearEffectHover()
        clearMediaHover()
        dropGuide.removeFromSuperview()
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        dropGuide.removeFromSuperview()
        if effectHover != nil || hasEffect(session) {
            dropEffect(session)
            return
        }
        if hasProjectItems(session) {
            defer { clearMediaHover() }
            // Resolve the window-local handle synchronously. No late provider
            // callback can reinsert an item after Undo or a sequence change.
            guard let model, let drag = projectDrag(session), drag.token == mediaHover?.token,
                  window?.windowScene?.activationState == .foregroundActive, drag.matches(project, model.project),
                  let last = mediaHover?.landing, let drop = landing(drag, at: session.location(in: self)),
                  last.track == drop.track, let item = drag.source.resolve(in: model.rootProject, path: model.timelinePath)
            else { return }
            zoom?.projectDrag = nil
            model.player.pause()
            model.placeItem(item, at: drop.start, track: drop.track)
            return
        }
        guard let model, let target = destination(session.location(in: self)) else { return }
        let track = target.row.map { rows[$0].id }
        let path = model.timelinePath
        guard localPhotos(session) else {
            let providers = session.items.map(\.itemProvider)
            guard !providers.isEmpty else { return }
            model.player.pause()
            Task { @MainActor in
                guard !model.retired, model.timelinePath == path else { return }
                await model.importDropped(providers, at: target.time, track: track)
            }
            return
        }
        guard let provider = session.items.first?.itemProvider else { return }
        provider.loadDataRepresentation(forTypeIdentifier: GalleryTransfer.type) { [weak self, weak model] data, _ in
            Task { @MainActor in
                guard let model, self?.model === model, model.timelinePath == path,
                      ProjectItemTransfer.ready(model) else { return }
                guard let data, let ids = try? JSONDecoder().decode([String].self, from: data), !ids.isEmpty else {
                    model.message = "Couldn’t read this selection. Try dragging it again."
                    return
                }
                model.player.pause()
                await model.importFromGallery(ids, at: target.time, track: track)
            }
        }
    }
}

private final class TimelineDropGuide: UIView {
    private let band = UIView()
    private let line = UIView()
    private let stamp = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        band.backgroundColor = UIColor.systemMint.withAlphaComponent(0.18)
        band.layer.borderColor = UIColor.systemMint.cgColor
        band.layer.borderWidth = 1
        line.backgroundColor = .systemMint
        stamp.backgroundColor = .systemMint
        stamp.textColor = .black
        stamp.textAlignment = .center
        stamp.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        stamp.adjustsFontSizeToFitWidth = true
        stamp.layer.cornerRadius = 4
        stamp.clipsToBounds = true
        [band, line, stamp].forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func show(_ target: TimelineDropTarget, viewport: CGRect, rate: FrameRate, automatic: Bool, track: String? = nil) {
        band.frame = automatic ? .zero : target.band
        let x = min(max(target.x, viewport.minX + 1), viewport.maxX - 1)
        line.frame = CGRect(x: x - 1, y: 0, width: 2, height: bounds.height)
        let width = min(viewport.width, track != nil ? 166 : automatic ? 146 : 104)
        let origin = max(viewport.minX, min(x - width / 2, viewport.maxX - width))
        stamp.frame = CGRect(x: origin, y: 7, width: width, height: 28)
        let direction = target.x < viewport.minX ? "← " : target.x >= viewport.maxX ? "→ " : ""
        let label = track.map { String($0.prefix(10)) + " · " } ?? (automatic ? "Auto · " : "")
        stamp.text = direction + label + rate.timecode(target.time)
    }
}
