import EditorCore
import SwiftUI
import UIKit

/// Track and Sync each occupy half the existing gutter. The separator is
/// inside Sync, so even an 88-point phone gutter has two full 44-point hits.
struct TrackStripLayout {
    static func gutter(width: CGFloat) -> CGFloat { width < 460 ? 88 : 94 }

    let badge: CGRect
    let icons: [CGRect]

    init(size: CGSize, badge: Bool, count: Int) {
        let width = min(size.width - 6, badge ? 34 : size.width)
        self.badge = CGRect(x: floor((size.width - width) / 2), y: size.height / 2 + 1, width: width, height: 22)
        let side = min(19, floor((size.width - 4) / CGFloat(count)) - 1)
        let left = floor((size.width - CGFloat(count) * (side + 1) + 1) / 2)
        icons = (0..<count).map { index in
            CGRect(x: left + CGFloat(index) * (side + 1), y: floor(size.height / 2 - 12 - side / 2),
                   width: side, height: side)
        }
    }
}

/// A plain UIButton configuration still acquires pill-shaped chrome on iOS
/// 26. Draw the label and symbols inside a custom button, keeping the system
/// menu, accessibility and touch tracking on the full rectangular control.
final class TimelineTrackButton: UIButton {
    private let caption = UILabel()
    private var marks: [UIImageView] = []
    private let separator = UIView()
    private let badge: Bool

    init(track: Track, sync: Bool) {
        let video = track.kind == .video
        let on = sync && track.syncLocked
        let accent = UIColor(video ? Studio.sky : Studio.mint)
        badge = !sync
        super.init(frame: .zero)
        clipsToBounds = true
        isAccessibilityElement = true
        backgroundColor = UIColor(on ? Studio.header : Studio.card)
        let symbols: [String]
        let symbolColor: UIColor
        if sync {
            accessibilityIdentifier = "timeline.syncLock.\(track.id)"
            accessibilityLabel = "\(track.name) sync lock"
            accessibilityValue = on ? "On" : "Off"
            accessibilityHint = track.locked ? "This track stays in place until unlocked."
                : "Moves later clips with ripple edits on other tracks."
            symbols = [on ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath"]
            symbolColor = on ? accent : UIColor(Studio.muted)
            caption.text = "Sync"
            caption.textColor = symbolColor
            separator.backgroundColor = UIColor(Studio.canvas)
            separator.isUserInteractionEnabled = false
            addSubview(separator)
        } else {
            // Keep simultaneous states visible. A lock must not obscure a mute.
            var states: [(name: String, symbol: String)] = []
            if track.muted { states.append(("Muted", "speaker.slash.fill")) }
            if track.hidden { states.append(("Hidden", "eye.slash.fill")) }
            if track.locked { states.append(("Locked", "lock.fill")) }
            accessibilityIdentifier = "track.\(track.id)"
            accessibilityLabel = "\(track.name) track controls"
            accessibilityValue = states.map(\.name).joined(separator: ", ")
            showsMenuAsPrimaryAction = true
            symbols = states.isEmpty ? [video ? "film" : "waveform"] : states.map(\.symbol)
            symbolColor = UIColor(states.isEmpty ? Studio.muted : Studio.gold)
            caption.text = track.name
            caption.textColor = .white
            caption.backgroundColor = video ? UIColor(red: 0.18, green: 0.41, blue: 0.65, alpha: 1)
                                            : UIColor(red: 0.08, green: 0.42, blue: 0.38, alpha: 1)
        }
        caption.textAlignment = .center
        caption.lineBreakMode = .byTruncatingTail
        caption.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .systemFont(ofSize: sync ? 11 : 12, weight: .semibold), maximumPointSize: 14)
        caption.adjustsFontForContentSizeCategory = true
        caption.isAccessibilityElement = false
        addSubview(caption)
        for symbol in symbols {
            let mark = UIImageView(image: UIImage(systemName: symbol))
            mark.contentMode = .scaleAspectFit
            mark.tintColor = symbolColor
            mark.isAccessibilityElement = false
            marks.append(mark)
            addSubview(mark)
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(track:sync:)") }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.65 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width >= 44, !marks.isEmpty else { return }
        let layout = TrackStripLayout(size: bounds.size, badge: badge, count: marks.count)
        caption.frame = layout.badge
        for (mark, frame) in zip(marks, layout.icons) { mark.frame = frame }
        separator.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
    }
}
