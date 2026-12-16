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
    private var peaks: (low: [Float], high: [Float])?
    private var peakTask: Task<Void, Never>?
    private var waitingForSound: AnyCancellable?
    private var soundMuted = false
    private var title = ""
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
            layer.borderWidth = isSelected ? 2 : 0
            accessibilityTraits = isSelected ? [.button, .selected] : .button
        }
    }

    // A project refresh can change streams without changing the clip ID or its frame.
    private func invalidateMedia() {
        request = UUID()
        waitingForSound = nil
        peakTask?.cancel()
        peakTask = nil
        peaks = nil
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

    private func showPeaks(_ samples: (low: [Float], high: [Float]), token: UUID) {
        guard token == request else { return }
        peaks = samples
        peakTask = nil
        setNeedsDisplay()
    }

    func display(_ clip: Clip, item: MediaItem, track: Track, model: EditorModel, range: TimeRange) {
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
        hasSound = !clip.freeze && (item.hasAudio || item.kind == .audio) && (audioOnly || model.project.playsOwnSound(clip))
        soundMuted = hasSound && (clip.muted || track.muted)
        if hasSound, item.audioStreamCount > 1, clip.audioStreamIndex < item.audioStreamCount {
            let stream = item.audioStream(clip.audioStreamIndex)?.label ?? "Track \(clip.audioStreamIndex + 1)"
            title = (clip.playsAllAudioStreams ? "All audio tracks" : stream) + " · " + title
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
        let details = [status, clip.label.map { $0.title + " label" }, disabledClip ? "Disabled" : nil].compactMap { $0 }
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
        layer.cornerRadius = 4
        layer.borderColor = UIColor(Studio.gold).cgColor
        clipsToBounds = true
        setNeedsDisplay()
        guard model.isOpen, words == nil else { return }

        if !audioOnly, item.kind == .video || item.kind == .image {
            let count = max(1, Int(ceil(bounds.width / 72)))
            Self.thumbnailRuns(in: range, count: count, still: item.kind == .image) { sample, tiles in
                model.timelineThumbnail(for: item, at: sample) { [weak self] image in
                    guard let self, self.request == token, let image else { return }
                    for index in tiles { self.images[index] = image }
                    self.setNeedsDisplay()
                }
            }
        }
        // Never show the first stream while the selected one is unavailable.
        guard hasSound, clip.audioStreamIndex < item.audioStreamCount else { return }
        let columns = max(1, Int(ceil(bounds.width)))
        let receive: (Waveform?) -> Void = { [weak self] waveform in
            guard let self, let waveform, self.request == token else { return }
            self.peakTask = Task.detached(priority: .utility) { [weak self] in
                guard !Task.isCancelled else { return }
                let reverse = range.end < range.start
                let source = reverse ? TimeRange(start: range.end, end: range.start) : range
                var samples = waveform.peaks(in: source, count: columns)
                if reverse {
                    samples.low.reverse()
                    samples.high.reverse()
                }
                guard !Task.isCancelled else { return }
                await self?.showPeaks(samples, token: token)
            }
        }
        waitingForSound = model.waveforms.timelineWaveform(for: clip, of: item, receive: receive)
    }

    // A still has one cached picture. At high zoom several consecutive video tiles also
    // share one sample. Ask once per run so each picture needs just one callback.
    private static func thumbnailRuns(in range: TimeRange, count: Int, still: Bool,
                                      visit: (Time, Range<Int>) -> Void) {
        if still {
            visit(.zero, 0..<count)
            return
        }
        let step = ThumbnailCache.step.flicks
        func sample(_ index: Int) -> Time {
            let source = range.start + range.duration.scaled(by: Double(index) / Double(count))
            return Time(flicks: source.flicks / step * step)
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
        let waveHeight: CGFloat = audioOnly ? max(0, bounds.height - 18) : (hasSound ? 16 : 0)
        let width = bounds.width / max(1, ceil(bounds.width / 72))
        for (index, image) in images {
            image.draw(in: CGRect(x: CGFloat(index) * width, y: 18, width: width,
                                  height: bounds.height - 18 - waveHeight))
        }
        if let peaks, let context = UIGraphicsGetCurrentContext() {
            let half = waveHeight / 2
            let mid = bounds.height - half
            context.setFillColor(UIColor(Studio.mint).withAlphaComponent(soundMuted ? 0.35 : 1).cgColor)
            for column in peaks.low.indices {
                let top = mid - half * CGFloat(peaks.high[column])
                let bottom = mid - half * CGFloat(peaks.low[column])
                context.fill(CGRect(x: CGFloat(column), y: top, width: 1, height: max(1, bottom - top)))
            }
        }
        if let words {
            let frame = CGRect(x: 8, y: 22, width: max(0, bounds.width - 16), height: max(0, bounds.height - 26))
            (words as NSString).draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                     attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                                                  .foregroundColor: UIColor.white], context: nil)
        }
        var textStart: CGFloat = 5
        if let labelTint {
            labelTint.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 5, height: bounds.height))
            textStart += 5
        }
        if disabledClip {
            UIImage(systemName: "nosign")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: textStart, y: 2, width: 14, height: 14))
            textStart += 18
        }
        if linked {
            UIImage(systemName: "link")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: textStart, y: 2, width: 16, height: 14))
            textStart += 18
        }
        if compound {
            UIImage(systemName: "square.stack.3d.up")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: textStart, y: 1, width: 15, height: 15))
            textStart += 18
        }
        if grouped {
            UIImage(systemName: "square.on.square")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: textStart, y: 2, width: 14, height: 14))
            textStart += 18
        }
        (title as NSString).draw(in: CGRect(x: textStart, y: 1, width: max(0, bounds.width - textStart - 5), height: 17),
                                 withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .medium),
                                                  .foregroundColor: UIColor.white])
    }
}
