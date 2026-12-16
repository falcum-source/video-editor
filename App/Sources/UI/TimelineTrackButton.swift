import EditorCore
import SwiftUI
import UIKit

/// A plain UIButton configuration still acquires pill-shaped chrome on iOS
/// 26. Draw the label and symbols inside a custom button, keeping the system
/// menu, accessibility and touch tracking on the full rectangular control.
final class TimelineTrackButton: UIButton {
    private let caption = UILabel()
    private var marks: [UIImageView] = []
    private let separator = UIView()
    private let badge: Bool

    enum Role { case menu, sync, output, lock }

    init(track: Track, role: Role) {
        let video = track.kind == .video
        let on: Bool
        switch role {
        case .menu: on = false
        case .sync: on = track.syncLocked
        case .output: on = video ? track.hidden : track.muted
        case .lock: on = track.locked
        }
        let accent = UIColor(video ? Studio.sky : Studio.mint)
        badge = role == .menu
        super.init(frame: .zero)
        clipsToBounds = true
        isAccessibilityElement = true
        backgroundColor = UIColor(on ? Studio.header : Studio.card)
        let symbols: [String]
        let symbolColor: UIColor
        if !badge {
            separator.backgroundColor = UIColor(Studio.canvas)
            separator.isUserInteractionEnabled = false
            addSubview(separator)
        }
        switch role {
        case .sync:
            accessibilityIdentifier = "timeline.syncLock.\(track.id)"
            accessibilityLabel = "\(track.name) sync lock"
            accessibilityValue = on ? "On" : "Off"
            accessibilityHint = track.locked ? "This track stays in place until unlocked."
                : "Moves later clips with ripple edits on other tracks."
            symbols = [on ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath"]
            symbolColor = on ? accent : UIColor(Studio.muted)
            caption.text = "Sync"
            caption.textColor = symbolColor
        case .output, .lock:
            let locking = role == .lock
            let action = locking ? "Lock" : video ? "Hide" : "Mute"
            let id = locking ? "lock" : video ? "hide" : "mute"
            let state = locking ? (on ? "Locked" : "Unlocked") :
                video ? (on ? "Hidden" : "Visible") : (on ? "Muted" : "Unmuted")
            accessibilityIdentifier = "timeline.\(id).\(track.id)"
            accessibilityLabel = "\(track.name) " + (locking ? "track lock" : video ? "visibility" : "mute")
            accessibilityValue = state
            accessibilityHint = locking ? "Prevents edits on this track." :
                video ? "Show or hide the picture." : "Mute or unmute the track."
            symbols = [locking ? (on ? "lock.fill" : "lock.open") :
                video ? (on ? "eye.slash.fill" : "eye") : (on ? "speaker.slash.fill" : "speaker.wave.2")]
            symbolColor = UIColor(on ? Studio.gold : Studio.muted)
            caption.text = action
            caption.textColor = symbolColor
        case .menu:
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
            for: .systemFont(ofSize: badge ? 12 : 11, weight: .semibold), maximumPointSize: 14)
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

    required init?(coder: NSCoder) { fatalError("Use init(track:role:)") }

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

/// Manual frames keep the four equal touch targets independent of font size,
/// without adding stack constraints for every track in a large sequence.
final class TimelineTrackRow: UIView {
    private let buttons: [TimelineTrackButton]

    init(_ buttons: [TimelineTrackButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        buttons.forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError("Use init(_:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width / CGFloat(buttons.count)
        for (i, button) in buttons.enumerated() {
            button.frame = CGRect(x: CGFloat(i) * width, y: 0, width: width, height: bounds.height)
        }
    }
}
