import Combine
import EditorCore
import SwiftUI
import UIKit

struct EditorTimeline: UIViewRepresentable {
    @ObservedObject var model: EditorModel

    func makeUIView(context: Context) -> TimelineSurface { TimelineSurface(frame: .zero) }
    func updateUIView(_ view: TimelineSurface, context: Context) { view.update(model) }
}

final class TimelineSurface: UIView, UIScrollViewDelegate {
    private let scroll = TimelineScroll()
    private let headers = UIView()
    private let ruler = TimelineRuler()
    private let playhead = UIView()
    private let rowHeight: CGFloat = 66
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var rows: [Track] = []
    private var media: [UUID: MediaItem] = [:]
    private var visible: [UUID: TimelineClip] = [:]
    private var pool: [TimelineClip] = []
    private var subscription: AnyCancellable?
    private weak var model: EditorModel?
    private var project: Project?
    private var opened = false
    private var position = Time.zero
    private var updating = false
    private var zoomStart: CGFloat?
    private var scrubbing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.bounces = false
        scroll.isDirectionalLockEnabled = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.accessibilityIdentifier = "editor.timeline"
        scroll.panGestureRecognizer.maximumNumberOfTouches = 1
        scroll.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        headers.clipsToBounds = true
        ruler.backgroundColor = .tertiarySystemBackground
        ruler.contentMode = .redraw
        playhead.backgroundColor = .systemBlue
        playhead.isUserInteractionEnabled = false
        [scroll, headers, ruler, playhead].forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func update(_ model: EditorModel) {
        let changed = self.model !== model
        if changed {
            self.model = model
            subscription = model.player.$time.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.followPlayer()
            }
        }
        if changed || project != model.project || opened != model.isOpen {
            project = model.project
            opened = model.isOpen
            rows = Array(model.project.videoTracks.reversed()) + model.project.audioTracks
            media = Dictionary(model.project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            scale.rate = model.project.settings.frameRate
            scale.duration = model.project.duration
            position = model.player.time.clamped(.zero, scale.duration)
            recycle(Set(visible.keys))
            headers.subviews.forEach { $0.removeFromSuperview() }
            for track in rows { headers.addSubview(header(track)) }
            setNeedsLayout()
        }
        for (id, clip) in visible { clip.isSelected = model.selection == id }
    }

    private func header(_ track: Track) -> UIButton {
        let button = UIButton(type: .system)
        button.backgroundColor = .tertiarySystemBackground
        button.setTitle(track.name, for: .normal)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.accessibilityLabel = "\(track.name) track controls"
        button.accessibilityIdentifier = "track.\(track.id)"
        button.showsMenuAsPrimaryAction = true
        func toggle(_ name: String, _ key: WritableKeyPath<Track, Bool>) -> UIAction {
            let id = track.id
            return UIAction(title: name, state: track[keyPath: key] ? .on : .off) { [weak self] _ in
                self?.model?.edit(name) { project in
                    guard let index = project.tracks.firstIndex(where: { $0.id == id }) else { return }
                    project.tracks[index][keyPath: key].toggle()
                }
            }
        }
        var actions = [toggle("Mute", \.muted), toggle("Lock", \.locked)]
        if track.kind == .video { actions.insert(toggle("Hide", \.hidden), at: 1) }
        button.menu = UIMenu(children: actions)
        let flags = [track.muted ? "Muted" : "", track.hidden ? "Hidden" : "", track.locked ? "Locked" : ""]
        button.accessibilityValue = flags.filter { !$0.isEmpty }.joined(separator: ", ")
        if track.locked || track.hidden || track.muted {
            button.setImage(UIImage(systemName: track.locked ? "lock.fill" : track.hidden ? "eye.slash" : "speaker.slash"), for: .normal)
        }
        return button
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updating = true
        let gutter: CGFloat = bounds.width < 460 ? 64 : 94
        let height = max(0, bounds.height - 30)
        headers.frame = CGRect(x: 0, y: 30, width: gutter, height: height)
        scroll.frame = CGRect(x: gutter, y: 30, width: max(0, bounds.width - gutter), height: height)
        ruler.frame = CGRect(x: gutter, y: 0, width: scroll.bounds.width, height: 30)
        playhead.frame = CGRect(x: scroll.frame.midX - 1, y: 0, width: 2, height: bounds.height)
        for (i, header) in headers.subviews.enumerated() {
            header.frame = CGRect(x: 0, y: CGFloat(i) * rowHeight, width: gutter - 2, height: rowHeight - 2)
        }
        scroll.contentSize = CGSize(width: scroll.bounds.width + scale.x(scale.duration),
                                    height: CGFloat(rows.count) * rowHeight)
        scroll.contentOffset = CGPoint(x: scale.x(position), y: min(scroll.contentOffset.y,
                                        max(0, scroll.contentSize.height - height)))
        updating = false
        paint()
    }

    private func followPlayer() {
        guard let model, !scrubbing, zoomStart == nil else { return }
        let next = model.player.time.clamped(.zero, scale.duration)
        guard next != position else { return }
        position = next
        scroll.contentOffset.x = scale.x(position)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrubbing = true
        model?.player.pause()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !updating else { return }
        if scrubbing && zoomStart == nil {
            let time = scale.time(scroll.contentOffset.x)
            if time != position {
                position = time
                model?.editorSeek(time)
            }
        }
        paint()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScrub() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrub() }

    private func finishScrub() {
        scrubbing = false
        scroll.contentOffset.x = scale.x(position)
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            model?.player.pause()
            scrubbing = false
            zoomStart = scale.pointsPerSecond
        case .changed:
            guard let initial = zoomStart else { return }
            // Keep the frame under the playhead, even when fingers move off centre.
            scale.zoom(from: initial, by: gesture.scale)
            setNeedsLayout()
        default:
            zoomStart = nil
            recycle(Set(visible.keys))
            setNeedsLayout()
        }
    }

    private func recycle(_ ids: Set<UUID>) {
        for id in ids {
            guard let view = visible.removeValue(forKey: id) else { continue }
            view.removeFromSuperview()
            if pool.count < 64 { pool.append(view) }
        }
    }

    private func paint() {
        guard let model, scroll.bounds.width > 0 else { return }
        headers.bounds.origin.y = scroll.contentOffset.y
        let padding = scroll.bounds.width / 2
        let left = scroll.contentOffset.x - padding
        ruler.update(scale, left: left)
        // Render long clips in bounded sections. Advancing one pixel doesn't start new media requests.
        let lower = floor(left / 256) * 256
        let upper = ceil((left + scroll.bounds.width) / 256) * 256
        var stale = Set(visible.keys)
        for (index, row) in rows.enumerated() {
            let y = CGFloat(index) * rowHeight
            guard y + rowHeight > scroll.bounds.minY, y < scroll.bounds.maxY else { continue }
            for clip in scale.visible(row.clips, in: lower..<upper) {
                guard let item = media[clip.mediaID] else { continue }
                stale.remove(clip.id)
                let start = max(lower, scale.x(clip.start)), end = min(upper, scale.x(clip.end))
                let frame = CGRect(x: padding + start, y: y + 2, width: max(1, end - start), height: rowHeight - 4)
                if zoomStart != nil && visible[clip.id] == nil { continue }
                let view = visible[clip.id] ?? pool.popLast() ?? TimelineClip()
                if view.superview != nil && view.frame == frame { continue }
                if view.superview == nil {
                    visible[clip.id] = view
                    scroll.addSubview(view)
                    view.removeTarget(nil, action: nil, for: .touchUpInside)
                    view.addTarget(self, action: #selector(selectClip(_:)), for: .touchUpInside)
                }
                view.frame = frame
                view.isSelected = model.selection == clip.id
                if zoomStart == nil {
                    let range = TimeRange(start: clip.sourceTime(at: max(clip.start, scale.time(start))),
                                          end: clip.sourceTime(at: min(clip.end, scale.time(end))))
                    view.display(clip, item: item, track: row, model: model, range: range)
                }
            }
        }
        recycle(stale)
    }

    @objc private func selectClip(_ sender: TimelineClip) {
        guard let id = visible.first(where: { $0.value === sender })?.key else { return }
        model?.selection = model?.selection == id ? nil : id
    }
}

// Short clips keep their true duration. In the surrounding gap, prefer the nearest clip.
private final class TimelineScroll: UIScrollView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit === self || hit is TimelineClip else { return hit }
        let clips = subviews.compactMap { $0 as? TimelineClip }.filter { $0.isEnabled }
        if let exact = clips.first(where: { $0.frame.contains(point) }) { return exact }
        let nearby = clips.filter { $0.point(inside: convert(point, to: $0), with: event) }
        if let nearest = nearby.min(by: { abs($0.frame.midX - point.x) < abs($1.frame.midX - point.x) }) {
            return nearest
        }
        return hit
    }
}

private final class TimelineRuler: UIView {
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var left: CGFloat = 0

    func update(_ scale: TimelineScale, left: CGFloat) {
        self.scale = scale
        self.left = left
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let step = scale.tickFrames
        let first = scale.rate.frameIndex(at: scale.time(left)) / step * step
        let last = scale.rate.frameIndex(at: scale.time(left + bounds.width))
        for index in stride(from: first, through: last, by: Int(step)) {
            let time = scale.rate.time(ofFrame: index)
            let x = scale.x(time) - left
            (scale.rate.timecode(time) as NSString).draw(at: CGPoint(x: x + 3, y: 3), withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel
            ])
            UIColor.secondaryLabel.setFill()
            UIRectFill(CGRect(x: x, y: 20, width: 1, height: 10))
        }
    }
}
