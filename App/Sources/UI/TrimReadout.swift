import Combine
import EditorCore
import UIKit

/// Replaces the ruler while a trim is active, clear of the dragging finger.
final class TrimReadout: UIView {
    private let title = UILabel()
    private let first = Endpoint()
    private let last = Endpoint()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        isUserInteractionEnabled = false
        isHidden = true
        title.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        title.textAlignment = .center
        title.adjustsFontSizeToFitWidth = true
        addSubview(title)
        addSubview(first)
        addSubview(last)
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = bounds.insetBy(dx: 4, dy: 0)
        let width = min(bounds.width / 2, 200)
        first.frame = CGRect(x: bounds.midX - width, y: 0, width: width, height: bounds.height)
        last.frame = CGRect(x: bounds.midX, y: 0, width: width, height: bounds.height)
    }

    func hide() {
        first.reset()
        last.reset()
        isHidden = true
    }

    func show(_ clip: Clip, drag: TimelineDrag, model: EditorModel, valid: Bool) {
        let rate = model.project.settings.frameRate
        let slip = drag.tool == .slip && valid
        isHidden = false
        title.isHidden = slip
        first.isHidden = !slip
        last.isHidden = !slip
        title.textColor = valid ? .systemYellow : .systemRed
        guard valid else { title.text = "\(drag.name) unavailable here"; return }
        if slip {
            let item = model.project.mediaItem(clip.mediaID)
            first.show("In", clip: clip, at: clip.start, item: item, model: model)
            last.show("Last", clip: clip, at: max(clip.start, clip.end - rate.frame), item: item, model: model)
        } else {
            let time = drag.tool == .ripple ? clip.duration : (drag.mode == .end ? clip.end : clip.start)
            let label = drag.tool == .ripple ? "Ripple · Duration" : drag.name
            title.text = "\(label)   \(rate.timecode(time))"
        }
    }

    func showPlacement(_ timecode: String?, copying: Bool) {
        isHidden = false
        title.isHidden = false
        first.isHidden = true
        last.isHidden = true
        let action = copying ? "Copy" : "Move"
        title.textColor = timecode == nil ? .systemRed : (copying ? .systemMint : .systemYellow)
        title.text = timecode.map { action + "   " + $0 } ?? action + " · Find empty space on an unlocked track"
    }

    private final class Endpoint: UIView {
        private let picture = UIImageView()
        private let timecode = UILabel()
        private var requests = SlipFrameRequests()
        private var pending: AnyCancellable?
        private var generation = UUID()
        private var mediaID: UUID?
        private var loadID: UUID?
        private var fileName: String?

        override init(frame: CGRect) {
            super.init(frame: frame)
            picture.contentMode = .scaleAspectFit
            timecode.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            timecode.adjustsFontSizeToFitWidth = true
            addSubview(picture)
            addSubview(timecode)
        }

        required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

        override func layoutSubviews() {
            super.layoutSubviews()
            let width = picture.isHidden ? 0 : min(68, bounds.width * 0.34)
            picture.frame = CGRect(x: 0, y: 2, width: width, height: 40)
            timecode.frame = bounds.insetBy(dx: 4, dy: 0).divided(atDistance: width, from: .minXEdge).remainder
        }

        func reset() {
            generation = UUID()
            pending = nil
            mediaID = nil
            picture.image = nil
            requests = SlipFrameRequests()
        }

        func show(_ label: String, clip: Clip, at position: Time, item: MediaItem?, model: EditorModel) {
            let time = item.map { ThumbnailSample.endpoint(of: clip, at: position, duration: $0.duration) }
                ?? clip.sourceTime(at: position)
            timecode.text = "\(label)  \(model.project.settings.frameRate.timecode(time))"
            picture.isHidden = item?.kind != .video
            setNeedsLayout()
            guard let item, !picture.isHidden else { return }
            let load = model.library.entry(item.id)?.loadID
            if item.id != mediaID || item.fileName != fileName || loadID != load {
                reset()
                mediaID = item.id
                fileName = item.fileName
                loadID = load
            }
            if let next = requests.request(time) { fetch(next, item: item, model: model) }
        }

        private func fetch(_ time: Time, item: MediaItem, model: EditorModel) {
            let token = generation
            guard let frame = model.thumbnails.frame(for: item, at: time, exact: true) else { reset(); return }
            pending = model.visibleThumbnail(frame, interactive: true) { [weak self, weak model] image in
                guard let self, let model, self.generation == token else { return }
                guard self.loadID == model.library.entry(item.id)?.loadID else { self.reset(); return }
                // Keep pictures advancing even when a finger outruns the
                // decoder. A new recording or another drag invalidates the token.
                if let image { self.picture.image = image }
                if let next = self.requests.finished() {
                    self.fetch(next, item: item, model: model)
                } else if image == nil {
                    self.reset()
                }
            }
        }
    }
}
