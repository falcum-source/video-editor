import SwiftUI

/// The selected tab opens onto its panel. Keep the full header as a touch target
/// even though the visible tab starts below the top of the strip.
struct WorkspaceStrip: View {
    static let surface = Color(red: 0.086, green: 0.102, blue: 0.141)
    static let edge = Color(red: 0.176, green: 0.200, blue: 0.259)

    var body: some View {
        Color(red: 0.114, green: 0.133, blue: 0.180)
            .overlay(alignment: .bottom) { Rectangle().fill(Self.edge).frame(height: 1) }
            .allowsHitTesting(false)
    }
}

private struct FocusedPanelKey: EnvironmentKey {
    static let defaultValue: EditorPane? = nil
}

extension EnvironmentValues {
    var focusedPanel: EditorPane? {
        get { self[FocusedPanelKey.self] }
        set { self[FocusedPanelKey.self] = newValue }
    }
}

/// Header icons share the same hit area as the tabs. Keep the symbols
/// inside the strip at accessibility sizes without reducing the target.
struct WorkspaceIcon: View {
    let symbol: String
    var pointSize: CGFloat = 16

    var body: some View {
        // VoiceOver can measure a plain button by the glyph alone. Make
        // the whole cell the label, with the symbol as decoration.
        Color.clear
            .frame(width: 44, height: 44)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: pointSize, weight: .medium))
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
    }
}

struct PanelCloseButton: View {
    let pane: EditorPane
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            WorkspaceIcon(symbol: "xmark", pointSize: 12)
                .foregroundStyle(Studio.muted)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close \(pane.rawValue) panel")
        .accessibilityHint("Reopen from Layout, Show panel.")
        .accessibilityIdentifier("panel.close." + pane.rawValue)
        .help("Close " + pane.rawValue)
        .transition(.identity)
    }
}

struct WorkspaceTab: View {
    @Environment(\.focusedPanel) private var focus
    let title: String
    let selected: Bool
    var adaptivePane: EditorPane?

    var body: some View {
        Group {
            if let adaptivePane {
                ViewThatFits {
                    Text(title).fixedSize().padding(.horizontal, 9)
                    Text(adaptivePane.shortTitle ?? title)
                        .fixedSize().padding(.horizontal, 3)
                    Image(systemName: adaptivePane.tabSymbol)
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 20, height: 20)
                }
            } else {
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        // A fixed weight and identical insets keep adjacent drag targets still.
        .font(.caption.weight(.medium))
        .foregroundStyle(selected ? Color.white : Color(red: 0.79, green: 0.82, blue: 0.88))
        .padding(.horizontal, adaptivePane == nil ? 9 : 0)
        .padding(.top, 6)
        .frame(minWidth: 44, minHeight: 44, maxHeight: adaptivePane == nil ? nil : 44)
        .background {
            if selected {
                WorkspaceStrip.edge
                    .overlay { WorkspaceStrip.surface.padding([.top, .horizontal], 1) }
                    .overlay(alignment: .top) {
                        let focused = adaptivePane != nil && focus == adaptivePane
                        Rectangle().fill(focused ? Studio.sky : Studio.muted.opacity(0.55))
                            .frame(height: focused ? 2 : 1)
                    }
                    .padding(.top, 7)
                    .padding(.horizontal, 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private extension EditorPane {
    var shortTitle: String? {
        switch self {
        case .controls: "Controls"
        case .mixer: "Mixer"
        default: nil
        }
    }

    var tabSymbol: String {
        switch self {
        case .project: "rectangle.stack"
        case .effects: "sparkles"
        case .controls: "slider.horizontal.3"
        case .source: "film"
        case .program: "play.rectangle"
        case .sequence: "rectangle.split.3x1"
        case .colour: "paintpalette"
        case .mixer: "slider.vertical.3"
        case .captions: "captions.bubble"
        case .transcript: "text.quote"
        }
    }
}
