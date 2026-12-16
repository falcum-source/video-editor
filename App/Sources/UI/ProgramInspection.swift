import EditorCore
import Observation
import SwiftUI
import UIKit

/// Shared by the picture and its menu, scoped to this editor window. During
/// a pan only the picture reads focus. The editor and player stay untouched.
@Observable
final class ProgramInspection {
    let comparison = ProgramComparison()
    private(set) var zoom: CGFloat?
    private var focus = ProgramPosition.centre
    var platform: SocialPlatform?

    var position: ProgramPosition { ProgramPosition(zoom: zoom, focus: focus) }

    func set(_ value: ProgramPosition) {
        if zoom != value.zoom { zoom = value.zoom }
        if focus != value.focus { focus = value.focus }
    }

    func choose(_ zoom: CGFloat?) {
        if comparison.choice != nil { comparison.close() }
        set(ProgramPosition(zoom: zoom, focus: focus))
    }
}

struct ProgramZoomMenu: View {
    let view: ProgramInspection
    var nested = false
    var source = false
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let current = ProgramPosition(zoom: view.zoom).title
        Menu {
            Section {
                choice(nil)
                ForEach(ProgramPosition.steps, id: \.self) { choice($0) }
            } footer: {
                Text(source ? "Drag to pan. Pinch to zoom. Double-tap to fit the source."
                     : "Drag to pan. Pinch to zoom. Double-tap to fit and edit the clip. Zoom only changes the view.")
            }
        } label: {
            if nested {
                Label(source ? "Source zoom" : "Program zoom", systemImage: "plus.magnifyingglass")
            } else {
                Color.clear
                    .frame(width: 64, height: 44)
                    .overlay {
                        HStack(spacing: 4) {
                            if textSize.isAccessibilitySize {
                                Image(systemName: view.zoom == nil ? "viewfinder" : "plus.magnifyingglass")
                                    .font(.system(size: 16))
                            } else {
                                Text(verbatim: current).monospacedDigit()
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                        }
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(view.zoom == nil ? Color.primary : Studio.sky)
                        .frame(width: 58, height: 25)
                        .background(Studio.card)
                    }
                    .contentShape(Rectangle())
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel(source ? "Source zoom" : "Program zoom")
        .accessibilityValue(current)
        .accessibilityHint(source ? "Inspect the source at a percentage of its pixel size. Choose Fit to see the whole picture."
                           : "Inspect the sequence at a percentage of its pixel size. Choose Fit for clip handles.")
        .help(source ? "Source zoom" : "Program zoom")
    }

    private func choice(_ value: CGFloat?) -> some View {
        let name = ProgramPosition(zoom: value).title
        return Button {
            view.choose(value)
        } label: {
            if value == view.zoom { Label(name, systemImage: "checkmark") }
            else { Text(verbatim: name) }
        }
        .accessibilityIdentifier((source ? "source.zoom." : "program.zoom.") + name)
    }
}

/// Keep the player at the fitted size even at 400% on a Retina display.
/// Only transform the existing layer. Resizing it on every gesture would
/// request new compositor sizes and disrupt Auto playback quality.
struct ProgramPicture<Surface: View, Handles: View>: View {
    let view: ProgramInspection
    let pixels: CGSize
    let guides: Set<ProgramGuide>
    var source = false
    var plate: ComparisonPlate? = nil
    @ViewBuilder let surface: () -> Surface
    @ViewBuilder let handles: () -> Handles
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { area in
            let frame = ProgramFraming(room: area.size, pixels: pixels, displayScale: displayScale,
                                       position: view.position)
            let layout = ProgramComparisonLayout(frame: frame, mode: plate?.selection.mode ?? .split)
            ZStack {
                surface()
                    .frame(width: frame.fit.width, height: frame.fit.height)
                    .background(Color.black)
                    .accessibilityLabel(source ? "Source preview" : "Video preview")
                    .scaleEffect(layout.scale)
                    .offset(layout.offset)
                if let plate {
                    ComparisonOverlay(plate: plate, layout: layout)
                }
                ProgramGuideOverlay(guides: guides, picture: layout.after, pixels: pixels, platform: view.platform)
                    .equatable()
                if plate == nil, view.zoom == nil {
                    handles().frame(width: frame.fit.width, height: frame.fit.height)
                } else if plate == nil {
                    ProgramHand(view: view, frame: frame)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(source ? "Inspect source picture" : "Inspect picture")
                        .accessibilityValue(view.position.title)
                        .accessibilityHint(source ? "Double-tap to restore Fit." : "Double-tap to restore Fit and edit the clip.")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { view.choose(nil) }
                        .accessibilityAction(named: "Pan left") { pan(frame, x: 1, y: 0) }
                        .accessibilityAction(named: "Pan right") { pan(frame, x: -1, y: 0) }
                        .accessibilityAction(named: "Pan up") { pan(frame, x: 0, y: 1) }
                        .accessibilityAction(named: "Pan down") { pan(frame, x: 0, y: -1) }
                }
            }
            .frame(width: area.size.width, height: area.size.height)
            .clipped()
        }
        .padding(source ? 0 : 6)
    }

    private func pan(_ frame: ProgramFraming, x: CGFloat, y: CGFloat) {
        view.set(frame.moved(from: .zero, to: CGPoint(x: x * frame.room.width / 3, y: y * frame.room.height / 3)))
    }
}

/// Only installed for an explicit inspection percentage. The normal Fit
/// view leaves every touch to the existing Motion and Mask gestures.
private struct ProgramHand: UIViewRepresentable {
    let view: ProgramInspection
    let frame: ProgramFraming

    func makeUIView(context: Context) -> HandView { HandView() }

    func updateUIView(_ uiView: HandView, context: Context) {
        uiView.inspection = view
        uiView.current = frame
    }

    final class HandView: UIView {
        weak var inspection: ProgramInspection?
        var current: ProgramFraming?
        private var start: (ProgramFraming, CGPoint)?

        init() {
            super.init(frame: .zero)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(move(_:)))
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(move(_:))))
            let tap = UITapGestureRecognizer(target: self, action: #selector(fit))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("Use init()") }

        @objc private func fit() { inspection?.choose(nil) }

        @objc private func move(_ recognizer: UIGestureRecognizer) {
            guard let current, let inspection, inspection.zoom != nil else { return }
            let point = recognizer.location(in: self)
            switch recognizer.state {
            case .began:
                let delta = (recognizer as? UIPanGestureRecognizer)?.translation(in: self) ?? .zero
                start = (current, CGPoint(x: point.x - delta.x, y: point.y - delta.y))
                fallthrough
            case .changed:
                guard let (before, anchor) = start, before.room == current.room,
                      before.fit == current.fit, before.fitZoom == current.fitZoom else { return }
                let factor = (recognizer as? UIPinchGestureRecognizer)?.scale ?? 1
                inspection.set(before.moved(from: anchor, to: point, magnification: factor))
            default:
                start = nil
            }
        }
    }
}
