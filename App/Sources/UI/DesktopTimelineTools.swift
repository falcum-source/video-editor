import SwiftUI

/// Measure only the space between pinned controls. Link, zoom and Export
/// never move when the edit menu folds in its four clipboard actions.
enum TimelineToolStrip {
    static let modes: [TimelineTool] = [.select, .splitEdit, .ripple, .roll, .slip, .slide]
    static let gap: CGFloat = 8
    static let voice: CGFloat = 64
    static let clips: CGFloat = 52
    // Media, Title, Split, Delete, Ripple delete, Track, Sound.
    static var common: CGFloat { CGFloat(modes.count + 7) * 44 + gap + voice }
    static var inlineWidth: CGFloat { common + 5 * 44 }
    static var menuWidth: CGFloat { common + clips }
}

@MainActor
final class TimelineToolSelection: ObservableObject {
    // Copy on drag is a separate mode in the ruler menu.
    @Published var selected: TimelineTool? = .select
}

struct DesktopTimelineTools: View {
    let controls: TimelineZoom
    @ObservedObject var selection: TimelineToolSelection

    var body: some View {
        HStack(spacing: 0) {
            ForEach(TimelineToolStrip.modes, id: \.self) { mode in
                let active = selection.selected == mode
                Button { controls.surface?.chooseTool(mode) } label: {
                    Image(systemName: mode.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(active ? Studio.sky : Studio.muted)
                        .frame(width: 40, height: 32)
                        .background(active ? Studio.sky.opacity(0.16) : Color.clear)
                        .overlay {
                            if active { Rectangle().strokeBorder(Studio.sky.opacity(0.55)) }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(mode.rawValue + " tool")
                .accessibilityHint(mode.instruction)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("timeline.tool." + mode.rawValue)
                .help(mode.rawValue + " · " + mode.instruction)
            }
        }
        .background {
            Rectangle().fill(Studio.canvas)
                .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge) }
                .frame(height: 36)
        }
    }
}
