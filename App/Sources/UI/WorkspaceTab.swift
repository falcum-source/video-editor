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

struct WorkspaceTab: View {
    let title: String
    let selected: Bool
    var compactSymbol: String?
    var adaptivePane: EditorPane?

    var body: some View {
        Group {
            if let compactSymbol {
                Image(systemName: compactSymbol).font(.system(size: 16, weight: .medium))
            } else if let adaptivePane {
                ViewThatFits {
                    Text(title).fixedSize().padding(.horizontal, 9)
                    Text(adaptivePane.shortTitle)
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
        .frame(minWidth: 44, minHeight: 44)
        .background {
            if selected {
                WorkspaceStrip.edge
                    .overlay { WorkspaceStrip.surface.padding([.top, .horizontal], 1) }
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
    var shortTitle: String {
        switch self {
        case .controls: "Controls"
        case .mixer: "Mixer"
        default: rawValue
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
