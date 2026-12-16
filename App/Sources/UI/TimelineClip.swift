import Combine
import EditorCore
import UIKit

@MainActor
final class TimelineClip: UIControl {
    var grouped = false
    private var linked = false
    private var compound = false
    private var request = UUID()
    private var images: [Int: UIImage] = [:]
    private var thumbnails: [AnyCancellable] = []
    private var bars: [CGRect] = []
    private var drawing: TimelineClipDrawing {
        TimelineClipDrawing(size: bounds.size, audioOnly: audioOnly, hasSound: hasSound)
    }
    private var peakTask: Task<Void, Never>?
    private var waitingForSound: AnyCancellable?
    private var soundMuted = false
    private var title = ""
    private var route: String?
    private var effects = false
    private var selectionEdge: CALayer?
    private var labelTint: UIColor?
    private var disabledClip = false
    private let slopes = CAShapeLayer()
    private let transitions = CAShapeLayer()
    private(set) var cutTime = Time.zero

    func showTransitions(_ windows: [TimeRange], scale: TimelineScale, left: CGFloat) {
        guard !windows.isEmpty else {
            if transitions.path != nil { transitions.path = nil }
            return
        }
        if transitions.superlayer == nil {
            transitions.fillColor = UIColor.systemOrange.withAlphaComponent(0.38).cgColor
            transitions.strokeColor = UIColor.systemOrange.cgColor
            transitions.lineWidth = 1.5
            if diamonds.superlayer != nil { layer.insertSublayer(transitions, below: diamonds) }
            else { layer.addSublayer(transitions) }
        }
        let path = UIBezierPath()
        for window in windows {
            let frame = CGRect(x: scale.x(window.start) - left, y: 1,
                               width: max(1, scale.x(window.duration)), height: bounds.height - 2)
            path.append(UIBezierPath(rect: frame))
            path.move(to: CGPoint(x: frame.minX, y: frame.maxY))
            path.addLine(to: CGPoint(x: frame.maxX, y: frame.minY))
        }
        transitions.path = path.cgPath
    }

    // The visible view can be just a slice of a long clip. Keep the slopes in source timeline coordinates.
    func showFades(_ clip: Clip, scale: TimelineScale, left: CGFloat) {
        guard clip.fadeIn > .zero || clip.fadeOut > .zero else {
            if slopes.path != nil { slopes.path = nil }
            return
        }
        if slopes.superlayer == nil {
            slopes.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
            slopes.strokeColor = UIColor.white.cgColor
            slopes.lineWidth = 1.5
            layer.insertSublayer(slopes, at: 0)
        }
        let path = UIBezierPath()
        func slope(from edge: Time, to tip: Time) {
            let x = scale.x(edge) - left
            path.move(to: CGPoint(x: x, y: 1))
            path.addLine(to: CGPoint(x: x, y: bounds.height - 1))
            path.addLine(to: CGPoint(x: scale.x(tip) - left, y: 1))
        }
        if clip.fadeIn > .zero { slope(from: clip.start, to: clip.start + clip.fadeIn) }
        if clip.fadeOut > .zero { slope(from: clip.end, to: clip.end - clip.fadeOut) }
        slopes.path = path.cgPath
    }

    private var audioOnly = false
    private var hasSound = false
    private var words: String?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -max(0, 44 - bounds.width) / 2, dy: 0).contains(point)
    }

    private let diamonds = CAShapeLayer()

    private var markers: TimelineDiamondIndex?
    private var geometry: (scale: TimelineScale, left: CGFloat)?

    func showKeyframes(_ clip: Clip, scale: TimelineScale, left: CGFloat, selected: Bool) {
        let mounting = markers == nil
        if mounting { markers = TimelineDiamondIndex(clip) }
        geometry = (scale, left)
        if mounting || isSelected != selected { isSelected = selected }
        else if selected { drawDiamonds() }
    }

    private func drawDiamonds() {
        guard let markers, let geometry else { return }
        let times = markers.visible(scale: geometry.scale, left: geometry.left,
                                    width: bounds.width, selected: isSelected)
        guard !times.isEmpty else {
            if diamonds.path != nil { diamonds.path = nil }
            return
        }
        let path = UIBezierPath()
        for time in times {
            let x = geometry.scale.x(time) - geometry.left
            let y = bounds.midY
            path.move(to: CGPoint(x: x, y: y - 6))
            path.addLine(to: CGPoint(x: x + 6, y: y))
            path.addLine(to: CGPoint(x: x, y: y + 6))
            path.addLine(to: CGPoint(x: x - 6, y: y))
            path.close()
        }
        if diamonds.superlayer == nil {
            diamonds.fillColor = UIColor(Studio.gold).cgColor
            diamonds.strokeColor = UIColor.black.cgColor
            layer.addSublayer(diamonds)
        }
        diamonds.path = path.cgPath
    }

    override var isSelected: Bool {
        didSet {
            drawDiamonds()
            layer.borderColor = UIColor(isSelected ? Studio.gold : Studio.canvas).cgColor
            if isSelected && selectionEdge == nil {
                // A dark inner keyline keeps the gold selection legible on
                // yellow or white footage. Never invalidate a thumbnail for it.
                let edge = CALayer()
                edge.borderWidth = 1
                edge.borderColor = UIColor(Studio.canvas).cgColor
                edge.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
                layer.addSublayer(edge)
                selectionEdge = edge
            }
            updateOutline()
            accessibilityTraits = isSelected ? [.button, .selected] : .button
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateOutline()
    }

    private func updateOutline() {
        // A short clip at Fit can be just a pixel or two. Keep its colour.
        let width: CGFloat = isSelected ? 2 : (bounds.width >= 5 ? 1 : 0)
        if layer.borderWidth != width { layer.borderWidth = width }
        guard let selectionEdge else { return }
        selectionEdge.isHidden = !isSelected || bounds.width < 8
        if !selectionEdge.isHidden { selectionEdge.frame = bounds.insetBy(dx: 2, dy: 2) }
    }

    // A project refresh can change streams without changing the clip ID or its frame.
    private func invalidateMedia() {
        request = UUID()
        thumbnails.removeAll(keepingCapacity: true)
        waitingForSound = nil
        peakTask?.cancel()
        peakTask = nil
        bars = []
        images.removeAll()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil {
            invalidateMedia()
            markers = nil
            geometry = nil
            diamonds.path = nil
        }
    }

    private func showPeaks(_ rects: [CGRect], token: UUID) {
        guard token == request else { return }
        bars = rects
        peakTask = nil
        setNeedsDisplay(drawing.waveform)
    }

    func display(_ clip: Clip, item: MediaItem, track: Track, model: EditorModel, slice: TimelineMediaSlice, hasSound: Bool) {
        // A scroll can replace only the visible slice of the same recording.
        // Subscribe to the new range before releasing the last listener for
        // shared samples or an active full-file waveform read.
        let previous = (waitingForSound, thumbnails)
        defer { withExtendedLifetime(previous) {} }
        invalidateMedia()
        let token = request
        cutTime = clip.start
        title = item.animation?.isAnimated == true ? "Animated · " + item.name : item.name
        audioOnly = track.kind == .audio
        words = item.kind == .title ? clip.title?.text : nil
        if let graphic = clip.graphic {
            title = words?.isEmpty == true ? "Graphic" : graphic.name
            if words?.isEmpty == true { words = item.name.isEmpty ? graphic.name : item.name }
        } else if words != nil { title = "Title" }
        self.hasSound = hasSound
        soundMuted = hasSound && (clip.muted || track.muted)
        route = hasSound ? TimelineClipHeader.route(clip, count: item.audioStreamCount) : nil
        effects = (!audioOnly && clip.effects.contains(where: \.enabled)) ||
            (hasSound && clip.audioEffects.contains(where: \.enabled))
        var audioName: String?
        if route != nil {
            let stream = item.audioStream(clip.audioStreamIndex)?.label ?? "Track \(clip.audioStreamIndex + 1)"
            let name = clip.playsAllAudioStreams ? "All audio tracks" : stream
            if clip.name != nil { audioName = name }
            title = name + " · " + title
        }
        if let name = clip.name { title = name }
        labelTint = clip.label?.swatch
        disabledClip = !clip.isEnabled
        accessibilityIdentifier = "editor.clip.\(clip.id)"
        accessibilityLabel = "\(clip.name ?? words ?? title), \(track.name)"
        isAccessibilityElement = true
        compound = item.kind == .sequence
        linked = clip.linkID != nil
        let state: String? = grouped ? (linked ? "Grouped, linked" : "Grouped") : (linked ? "Linked" : nil)
        let status = soundMuted ? (state.map { $0 + ", muted" } ?? "Muted") : state
        let details = [status, clip.label.map { $0.title + " label" }, disabledClip ? "Disabled" : nil,
                       audioName, effects ? "Effects enabled" : nil].compactMap { $0 }
        accessibilityValue = details.isEmpty ? nil : details.joined(separator: ", ")
        accessibilityHint = compound ? "Double tap the clip on the timeline or choose Open Nested Sequence in Clip actions." : nil
        isEnabled = !track.locked
        backgroundColor = audioOnly
            ? UIColor(red: 0.08, green: 0.34, blue: 0.32, alpha: 1)
            : UIColor(red: 0.10, green: 0.29, blue: 0.46, alpha: 1)
        if words != nil { backgroundColor = UIColor(red: 0.46, green: 0.26, blue: 0.56, alpha: 1) }
        if item.kind == .adjustment { backgroundColor = UIColor(red: 0.56, green: 0.21, blue: 0.36, alpha: 1) }
        if compound { backgroundColor = UIColor(red: 0.22, green: 0.26, blue: 0.54, alpha: 1) }
        // A disabled clip must still accept selection so it can be enabled again.
        alpha = disabledClip ? 0.48 : (track.hidden || track.locked ? 0.55 : 1)
        layer.cornerRadius = 0
        clipsToBounds = true
        setNeedsDisplay()
        guard model.isOpen, words == nil else { return }

        let layout = drawing
        if !audioOnly, item.kind == .video || item.kind == .image {
            Self.thumbnailRuns(in: slice, count: layout.tileCount, still: item.kind == .image) { sample, tiles in
                guard let frame = model.thumbnails.frame(for: item, at: sample.time, exact: sample.exact) else { return }
                let ticket = model.visibleThumbnail(frame) { [weak self] image in
                    guard let self, self.request == token, let image else { return }
                    for index in tiles { self.images[index] = image }
                    self.setNeedsDisplay(self.drawing.tiles(tiles).integral)
                }
                if let ticket { thumbnails.append(ticket) }
            }
        }
        // Never show the first stream while the selected one is unavailable.
        guard hasSound, clip.audioStreamIndex < item.audioStreamCount else { return }
        let receive: (Waveform?) -> Void = { [weak self] waveform in
            guard let self, let waveform, self.request == token else { return }
            self.peakTask = Task.detached(priority: .utility) { [weak self] in
                guard !Task.isCancelled else { return }
                let rects = layout.bars(waveform, in: slice)
                guard !Task.isCancelled else { return }
                await self?.showPeaks(rects, token: token)
            }
        }
        waitingForSound = model.waveforms.timelineWaveform(for: clip, of: item, receive: receive)
    }

    // A still has one cached picture. At high zoom several consecutive video tiles also
    // share one sample. Ask once per run so each picture needs just one callback.
    private static func thumbnailRuns(in slice: TimelineMediaSlice, count: Int, still: Bool,
                                      visit: (ThumbnailSample, Range<Int>) -> Void) {
        if still || slice.clip.freeze {
            visit(ThumbnailSample(still ? .zero : slice.clip.sourceStart, exact: !still), 0..<count)
            return
        }
        let range = slice.clip.sourceRange
        func sample(_ index: Int) -> ThumbnailSample {
            ThumbnailSample.tile(at: slice.sample(index, of: count), in: range, reversed: slice.clip.reversed)
        }
        var first = 0
        var current = sample(0)
        for index in 1..<count {
            let next = sample(index)
            guard next != current else { continue }
            visit(current, first..<index)
            first = index
            current = next
        }
        visit(current, first..<count)
    }

    override func draw(_ rect: CGRect) {
        let layout = drawing
        for index in layout.visibleTiles(in: rect) {
            images[index]?.draw(in: layout.tiles(index..<(index + 1)))
        }
        if !bars.isEmpty, layout.needsWaveform(in: rect), let context = UIGraphicsGetCurrentContext() {
            context.setFillColor(UIColor(Studio.mint).withAlphaComponent(soundMuted ? 0.35 : 1).cgColor)
            context.fill(bars)
        }
        if let words {
            let frame = CGRect(x: 8, y: 22, width: max(0, bounds.width - 16), height: max(0, bounds.height - 26))
            (words as NSString).draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                     attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                                                  .foregroundColor: UIColor.white], context: nil)
        }
        if let labelTint {
            labelTint.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 5, height: bounds.height))
        }
        guard rect.minY < 18 else { return }
        let strip = TimelineClipHeader(width: bounds.width, labelled: labelTint != nil, disabled: disabledClip,
                                       linked: linked, nested: compound, grouped: grouped, route: route, effects: effects)
        for icon in strip.icons {
            UIImage(systemName: icon.value)?.withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: icon.frame)
        }
        for badge in strip.badges {
            UIColor(Studio.canvas).setFill()
            UIRectFill(badge.frame)
            (badge.value as NSString).draw(in: badge.frame, withAttributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
                .paragraphStyle: Self.centred,
                .foregroundColor: UIColor(badge.value == "FX" ? Studio.lilac : Studio.mint)
            ])
        }
        if !strip.title.isEmpty {
            (title as NSString).draw(in: strip.title, withAttributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .medium),
                .paragraphStyle: Self.tail, .foregroundColor: UIColor.white
            ])
        }
    }

    private static let tail: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    private static let centred: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return style
    }()
}
