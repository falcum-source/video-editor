import EditorCore
import UIKit

@MainActor
final class TimelineClip: UIControl {
    private var linked = false
    private var request = UUID()
    private var images: [Int: UIImage] = [:]
    private var peaks: (low: [Float], high: [Float])?
    private var peakTask: Task<Void, Never>?
    private var title = ""
    private let slopes = CAShapeLayer()
    private let transitions = CAShapeLayer()
    private(set) var cutTime = Time.zero

    func showTransitions(_ windows: [TimeRange], scale: TimelineScale, left: CGFloat) {
        if transitions.superlayer == nil {
            transitions.fillColor = UIColor.systemOrange.withAlphaComponent(0.38).cgColor
            transitions.strokeColor = UIColor.systemOrange.cgColor
            transitions.lineWidth = 1.5
            layer.addSublayer(transitions)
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
        if slopes.superlayer == nil {
            slopes.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
            slopes.strokeColor = UIColor.white.cgColor
            slopes.lineWidth = 1.5
            layer.addSublayer(slopes)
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

    func showKeyframes(_ clip: Clip, scale: TimelineScale, left: CGFloat) {
        let path = UIBezierPath()
        for time in KeyframeTrack.positions(in: clip) {
            let x = scale.x(time) - left
            guard x >= 0, x <= bounds.width else { continue }
            let y = bounds.midY
            path.move(to: CGPoint(x: x, y: y - 6))
            path.addLine(to: CGPoint(x: x + 6, y: y))
            path.addLine(to: CGPoint(x: x, y: y + 6))
            path.addLine(to: CGPoint(x: x - 6, y: y))
            path.close()
        }
        if diamonds.superlayer == nil {
            diamonds.fillColor = UIColor.systemYellow.cgColor
            diamonds.strokeColor = UIColor.black.cgColor
            layer.addSublayer(diamonds)
        }
        diamonds.path = path.cgPath
    }

    override var isSelected: Bool {
        didSet {
            diamonds.isHidden = !isSelected
            layer.borderWidth = isSelected ? 2 : 0
            accessibilityTraits = isSelected ? [.button, .selected] : .button
        }
    }

    // A project refresh can change streams without changing the clip ID or its frame.
    private func invalidateMedia() {
        request = UUID()
        peakTask?.cancel()
        peakTask = nil
        peaks = nil
        images.removeAll()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil { invalidateMedia() }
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
        title = item.name
        audioOnly = track.kind == .audio
        words = item.kind == .title ? clip.title?.text : nil
        if words != nil { title = "Title" }
        hasSound = item.hasAudio && (audioOnly || model.project.playsOwnSound(clip))
        if hasSound, item.audioStreamCount > 1, clip.audioStreamIndex < item.audioStreamCount {
            let stream = item.audioStream(clip.audioStreamIndex)?.label ?? "Track \(clip.audioStreamIndex + 1)"
            title = (clip.playsAllAudioStreams ? "All audio tracks" : stream) + " · " + title
        }
        accessibilityIdentifier = "editor.clip.\(clip.id)"
        accessibilityLabel = "\(words ?? title), \(track.name)"
        isAccessibilityElement = true
        linked = clip.linkID != nil
        accessibilityValue = linked ? "Linked" : nil
        isEnabled = !track.locked
        backgroundColor = audioOnly ? .systemTeal.withAlphaComponent(0.42) : .systemBlue.withAlphaComponent(0.52)
        if words != nil { backgroundColor = .systemPurple.withAlphaComponent(0.65) }
        alpha = track.hidden || track.locked ? 0.55 : 1
        layer.cornerRadius = 4
        layer.borderColor = UIColor.white.cgColor
        clipsToBounds = true
        setNeedsDisplay()
        guard model.isOpen, words == nil else { return }

        if !audioOnly {
            let count = max(1, Int(ceil(bounds.width / 72)))
            for index in 0..<count {
                let source = range.start + range.duration.scaled(by: Double(index) / Double(count))
                let step = ThumbnailCache.step.flicks
                let sample = Time(flicks: source.flicks / step * step)
                model.timelineThumbnail(for: item, at: sample) { [weak self] image in
                    guard let self, self.request == token else { return }
                    self.images[index] = image
                    self.setNeedsDisplay()
                }
            }
        }
        // The cache defaults an unavailable stream to track one. Wait for the correct metadata instead.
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
        if let ready = model.waveforms.waveform(for: clip, of: item, completion: receive) { receive(ready) }
    }

    override func draw(_ rect: CGRect) {
        let waveHeight: CGFloat = audioOnly ? 40 : (hasSound ? 16 : 0)
        let width = bounds.width / max(1, ceil(bounds.width / 72))
        for (index, image) in images {
            image.draw(in: CGRect(x: CGFloat(index) * width, y: 18, width: width,
                                  height: bounds.height - 18 - waveHeight))
        }
        if let peaks, let context = UIGraphicsGetCurrentContext() {
            let half = waveHeight / 2
            let mid = bounds.height - half
            context.setFillColor(UIColor.systemMint.cgColor)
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
        let textStart: CGFloat = linked ? 23 : 5
        if linked {
            UIImage(systemName: "link")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: 4, y: 2, width: 16, height: 14))
        }
        (title as NSString).draw(in: CGRect(x: textStart, y: 1, width: max(0, bounds.width - textStart - 5), height: 17),
                                 withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .medium),
                                                  .foregroundColor: UIColor.white])
    }
}
