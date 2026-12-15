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
            first.show("In", time: clip.sourceTime(at: clip.start), item: item, model: model)
            last.show("Last", time: clip.sourceTime(at: clip.end - rate.frame), item: item, model: model)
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
        private var mediaID: UUID?
        private var sample: Int64?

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

        func show(_ label: String, time: Time, item: MediaItem?, model: EditorModel) {
            timecode.text = "\(label)  \(model.project.settings.frameRate.timecode(time))"
            picture.isHidden = item?.kind != .video
            setNeedsLayout()
            guard let item, !picture.isHidden else { return }
            // The thumbnail service samples every half second. The timecode still changes on each frame.
            let index = time.flicks / ThumbnailCache.step.flicks
            guard item.id != mediaID || index != sample else { return }
            if item.id != mediaID { picture.image = nil }
            mediaID = item.id
            sample = index
            model.timelineThumbnail(for: item, at: time) { [weak self] image in
                guard let self, self.mediaID == item.id, self.sample == index else { return }
                self.picture.image = image
            }
        }
    }
}
